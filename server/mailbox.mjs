import { createHash, randomBytes, timingSafeEqual } from 'node:crypto';
import { createServer } from 'node:http';
import { DatabaseSync } from 'node:sqlite';

const randomToken = () => randomBytes(32).toString('base64url');
const tokenPattern = /^[A-Za-z0-9_-]{43}$/;
const hash = (value) => createHash('sha256').update(value).digest();

function matches(value, digest) {
  return typeof value === 'string' && Boolean(digest)
    && timingSafeEqual(hash(value), Buffer.from(digest));
}

function fail(status, message) {
  throw Object.assign(new Error(message), { status });
}

async function readJson(request) {
  const chunks = [];
  let size = 0;
  for await (const chunk of request) {
    size += chunk.length;
    if (size > 65536) fail(413, 'request too large');
    chunks.push(chunk);
  }
  try {
    const value = JSON.parse(Buffer.concat(chunks).toString('utf8'));
    if (value && typeof value === 'object' && !Array.isArray(value)) return value;
  } catch {
    // Invalid JSON is a client error.
  }
  fail(400, 'expected a JSON object');
}

export function createMailboxServer({ databasePath, setupToken, wake, turn, now = Date.now }) {
  if (!tokenPattern.test(setupToken ?? '')) throw new Error('set a random 32-byte base64url setup token');
  const setupDigest = hash(setupToken);
  const database = new DatabaseSync(databasePath);
  database.exec(`
    PRAGMA journal_mode = WAL;
    CREATE TABLE IF NOT EXISTS devices (
      id TEXT PRIMARY KEY, receive_hash BLOB NOT NULL, send_hash BLOB NOT NULL,
      push_token TEXT, last_wake INTEGER, last_turn INTEGER
    );
    CREATE TABLE IF NOT EXISTS messages (
      device_id TEXT NOT NULL, id TEXT NOT NULL, envelope TEXT NOT NULL,
      expires INTEGER NOT NULL, acknowledged INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (device_id, id)
    );
    CREATE INDEX IF NOT EXISTS messages_expiry ON messages(expires);
  `);
  const prune = database.prepare('DELETE FROM messages WHERE expires <= ?');
  const cleanup = setInterval(() => prune.run(now()), 30000);
  cleanup.unref();
  const server = createServer(async (request, response) => {
    const send = (status, data) => {
      response.writeHead(status, {
        'Content-Type': 'application/json',
        'Cache-Control': 'no-store',
      });
      response.end(JSON.stringify(data));
    };
    try {
      const url = new URL(request.url, 'http://localhost');
      const method = request.method;
      const bearer = request.headers.authorization?.match(/^Bearer (\S+)$/)?.[1];
      if (method === 'GET' && url.pathname === '/health') return send(200, { ok: true });
      if (method === 'POST' && url.pathname === '/v1/devices') {
        if (!matches(bearer, setupDigest)) fail(404, 'not found');
        const deviceId = randomToken();
        const receiveToken = randomToken();
        const sendToken = randomToken();
        database.prepare('INSERT INTO devices (id, receive_hash, send_hash) VALUES (?, ?, ?)')
          .run(deviceId, hash(receiveToken), hash(sendToken));
        return send(201, { deviceId, receiveToken, sendToken });
      }

      const route = url.pathname.match(/^\/v1\/devices\/([A-Za-z0-9_-]{43})\/(messages|push|turn)(?:\/([A-Za-z0-9_-]{22,64}))?$/);
      if (!route) fail(404, 'not found');
      const [, deviceId, resource, messageId] = route;
      const device = database.prepare('SELECT * FROM devices WHERE id = ?').get(deviceId);
      const isDelivery = resource === 'messages' && method === 'POST' && !messageId;
      if (!matches(bearer, isDelivery ? device?.send_hash : device?.receive_hash)) {
        fail(404, 'not found');
      }

      if (resource === 'push' && method === 'PUT' && !messageId) {
        const { token } = await readJson(request);
        if (token !== null && (typeof token !== 'string' || !/^\S{1,4096}$/.test(token))) {
          fail(400, 'invalid push token');
        }
        database.prepare('UPDATE devices SET push_token = ? WHERE id = ?').run(token, deviceId);
        return send(200, { ok: true });
      }

      if (resource === 'turn' && method === 'POST' && !messageId && turn) {
        const timestamp = now();
        const quota = database.prepare(`
          UPDATE devices SET last_turn = ?
          WHERE id = ? AND (last_turn IS NULL OR last_turn <= ?)
        `).run(timestamp, deviceId, timestamp - 10000);
        if (!quota.changes) fail(429, 'wait before requesting TURN credentials again');
        let credentials;
        try {
          credentials = await turn();
        } catch {
          fail(502, 'TURN provider unavailable');
        }
        return send(200, credentials);
      }

      if (resource !== 'messages') fail(404, 'not found');

      if (isDelivery) {
        const { id, envelope, expiresAt, notify = false } = await readJson(request);
        const timestamp = now();
        if (typeof id !== 'string' || !/^[A-Za-z0-9_-]{22,64}$/.test(id)
            || typeof envelope !== 'string' || !/^[A-Za-z0-9_-]{1,48000}$/.test(envelope)
            || !Number.isSafeInteger(expiresAt) || expiresAt <= timestamp
            || expiresAt > timestamp + 120000 || typeof notify !== 'boolean') {
          fail(400, 'invalid message');
        }
        prune.run(timestamp);
        const existing = database.prepare('SELECT 1 FROM messages WHERE device_id = ? AND id = ?')
          .get(deviceId, id);
        if (existing) return send(200, { queued: true, duplicate: true });
        const { count } = database.prepare('SELECT count(*) AS count FROM messages WHERE device_id = ?')
          .get(deviceId);
        if (count >= 128) fail(429, 'mailbox full');
        database.prepare('INSERT INTO messages (device_id, id, envelope, expires) VALUES (?, ?, ?, ?)')
          .run(deviceId, id, envelope, expiresAt);
        let wakeAccepted = false;
        if (notify && wake) {
          const route = database.prepare(`
            UPDATE devices SET last_wake = ?
            WHERE id = ? AND push_token IS NOT NULL AND (last_wake IS NULL OR last_wake <= ?)
            RETURNING push_token
          `).get(timestamp, deviceId, timestamp - 5000);
          if (route) {
            try {
              await wake(route.push_token, id, expiresAt);
              wakeAccepted = true;
            } catch {
              // The envelope remains available over HTTP until it expires.
            }
          }
        }
        return send(202, { queued: true, wakeAccepted });
      }

      if (method === 'GET' && !messageId) {
        const messages = database.prepare(`
          SELECT id, envelope, expires AS expiresAt FROM messages
          WHERE device_id = ? AND expires > ? AND acknowledged = 0 ORDER BY rowid LIMIT 64
        `).all(deviceId, now());
        return send(200, { messages });
      }

      if (method === 'DELETE' && messageId) {
        database.prepare('UPDATE messages SET acknowledged = 1 WHERE device_id = ? AND id = ?')
          .run(deviceId, messageId);
        return send(200, { ok: true });
      }
      fail(404, 'not found');
    } catch (error) {
      if (!response.destroyed) send(error.status ?? 500, {
        error: error.status ? error.message : 'internal error',
      });
    }
  });
  server.on('close', () => {
    clearInterval(cleanup);
    database.close();
  });
  return server;
}
