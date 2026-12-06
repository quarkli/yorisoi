import { createPublicKey, randomBytes, verify } from 'node:crypto';
import { createServer } from 'node:http';
import { fileURLToPath } from 'node:url';
import { WebSocket, WebSocketServer } from 'ws';

const idPattern = /^[A-Za-z0-9_-]{43}$/;
const messagePattern = /^[A-Za-z0-9_-]{22}$/;
const ed25519Prefix = Buffer.from('302a300506032b6570032100', 'hex');

export function createRelay() {
  const online = new Map();
  const server = createServer((request, response) => {
    const healthy = request.method === 'GET' && request.url === '/health';
    response.writeHead(healthy ? 200 : 404, { 'Content-Type': 'application/json' });
    response.end(JSON.stringify({ ok: healthy }));
  });
  const sockets = new WebSocketServer({ server, path: '/live', maxPayload: 8192 });

  sockets.on('connection', (socket) => {
    let id;
    let count = 0;
    let windowStart = Date.now();
    const nonce = randomBytes(32).toString('base64url');
    const deadline = setTimeout(() => socket.close(1008), 5000);
    const send = (target, frame) => {
      if (target?.readyState !== WebSocket.OPEN || target.bufferedAmount > 65536) return false;
      target.send(JSON.stringify(frame));
      return true;
    };
    send(socket, { type: 'challenge', nonce });
    socket.on('error', () => socket.terminate());
    socket.on('close', () => {
      clearTimeout(deadline);
      if (online.get(id) === socket) online.delete(id);
    });
    socket.on('message', (data, binary) => {
      if (binary) return socket.close(1003);
      let frame;
      try {
        frame = JSON.parse(data.toString());
      } catch {
        return socket.close(1008);
      }
      if (!frame || typeof frame !== 'object') return socket.close(1008);
      if (!id) {
        const { type, id: requested, signature } = frame;
        if (type !== 'register' || typeof requested !== 'string' || !idPattern.test(requested)
            || typeof signature !== 'string' || !/^[A-Za-z0-9_-]{86}$/.test(signature)) {
          return socket.close(1008);
        }
        const bytes = Buffer.from(requested, 'base64url');
        if (bytes.toString('base64url') !== requested) return socket.close(1008);
        const key = createPublicKey({
          key: Buffer.concat([ed25519Prefix, bytes]), format: 'der', type: 'spki',
        });
        if (!verify(null, Buffer.from(`yorisoi.relay.v1:${nonce}`), key, Buffer.from(signature, 'base64url'))) {
          return socket.close(1008);
        }
        clearTimeout(deadline);
        id = requested;
        online.get(id)?.close(1000);
        online.set(id, socket);
        return send(socket, { type: 'ready' });
      }
      if (online.get(id) !== socket) return;

      const now = Date.now();
      if (now - windowStart >= 10000) {
        windowStart = now;
        count = 0;
      }
      if (++count > 20) return socket.close(1008);
      const { type, to, messageId, expiresAt, envelope } = frame;
      if (type !== 'relay' || typeof to !== 'string' || !idPattern.test(to) || to === id ||
          typeof messageId !== 'string' || !messagePattern.test(messageId) ||
          !Number.isSafeInteger(expiresAt) || expiresAt <= now || expiresAt > now + 60000 ||
          typeof envelope !== 'string' || !/^[A-Za-z0-9_-]{1,4096}$/.test(envelope)) {
        return socket.close(1008);
      }
      const sent = send(online.get(to), { type: 'event', from: id, messageId, expiresAt, envelope });
      send(socket, { type: 'delivery', messageId, sent });
    });
  });
  return server;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const host = process.env.YORISOI_HOST ?? '127.0.0.1';
  const port = Number(process.env.YORISOI_PORT ?? process.env.PORT ?? '8080');
  createRelay().listen(port, host, () => console.log(`Yorisoi relay on ${host}:${port}`));
}
