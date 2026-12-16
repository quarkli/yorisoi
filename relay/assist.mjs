import { randomBytes } from 'node:crypto';
import { WebSocket, WebSocketServer } from 'ws';

const idFormat = /^[A-Za-z0-9_-]{43}$/;
const sessionFormat = /^[A-Za-z0-9_-]{22}$/;
const frameLimit = 16 * 1024;
const sessionLimit = 10 * 60 * 1000;

export function createAssistRelay(online, verifyIdentity) {
  const sockets = new WebSocketServer({ noServer: true, maxPayload: frameLimit });
  const sessions = new Map();
  const active = new Map();

  function finish(socket, code) {
    if (socket.readyState !== WebSocket.OPEN) return;
    socket.send(JSON.stringify({ type: 'closed' }));
    socket.close(code);
  }

  function end(session, code = 1000) {
    sessions.delete(session.id);
    clearTimeout(session.expiry);
    for (const { id, socket } of session.members.values()) {
      active.delete(id);
      finish(socket, code);
    }
    session.members.clear();
  }

  sockets.on('connection', (socket) => {
    const nonce = randomBytes(32).toString('base64url');
    let session;
    let leg;
    let sentBytes = 0;
    let windowStart = Date.now();
    const reject = () => finish(socket, 1008);
    const deadline = setTimeout(reject, 8000);
    socket.send(JSON.stringify({ type: 'challenge', nonce }));
    socket.on('error', () => socket.terminate());
    socket.on('close', () => {
      clearTimeout(deadline);
      if (session && sessions.get(session.id) === session) end(session);
    });
    socket.on('message', (payload, binary) => {
      if (!session) {
        if (binary || payload.length > 512) return reject();
        let frame;
        try {
          frame = JSON.parse(payload.toString());
        } catch {
          return reject();
        }
        if (!frame || frame.type !== 'join') return reject();
        const { id, peer, call, role, signature } = frame;
        if (typeof id !== 'string' || typeof peer !== 'string' ||
            !idFormat.test(id) || !idFormat.test(peer) || id === peer ||
            typeof call !== 'string' || !sessionFormat.test(call) ||
            (role !== 'family' && role !== 'companion') ||
            !online.has(id) || !online.has(peer) || active.has(id) ||
            !verifyIdentity(id, JSON.stringify(['yorisoi.assist.v1', nonce, id, peer, call, role]), signature)) {
          return reject();
        }
        const existing = sessions.get(call);
        if (existing) {
          const [other] = existing.members.values();
          if (existing.members.size !== 1 || other.id !== peer || other.peer !== id ||
              other.role === role || other.control !== online.get(peer)) {
            return reject();
          }
        }
        clearTimeout(deadline);
        session = existing ?? { id: call, members: new Map() };
        leg = { id, peer, role, socket, control: online.get(id) };
        session.members.set(id, leg);
        active.set(id, session);
        if (!existing) {
          sessions.set(call, session);
          // Both sides may join while the companion's countdown runs.
          session.expiry = setTimeout(() => end(session), 30000);
          return;
        }
        clearTimeout(session.expiry);
        session.expiry = setTimeout(() => end(session), sessionLimit);
        for (const member of session.members.values()) {
          member.socket.send(JSON.stringify({ type: 'ready' }));
        }
        return;
      }
      if (sessions.get(session.id) !== session) return;
      const target = session.members.get(leg.peer);
      if (!binary || !target || target.control !== online.get(leg.peer) ||
          leg.control !== online.get(leg.id) || payload.length < 30 ||
          (leg.role === 'family' && payload.length > 1024)) return end(session, 1008);
      const now = Date.now();
      if (now - windowStart >= 10000) {
        windowStart = now;
        sentBytes = 0;
      }
      sentBytes += payload.length;
      const budget = leg.role === 'family' ? 32 * 1024 : 4 * 1024 * 1024;
      if (sentBytes > budget || target.socket.readyState !== WebSocket.OPEN ||
          target.socket.bufferedAmount > 384 * 1024) return end(session, 1013);
      target.socket.send(payload, { binary: true });
    });
  });

  return {
    sockets,
    controlClosed(id, socket) {
      const session = active.get(id);
      if (session?.members.get(id)?.control === socket) end(session);
    },
  };
}
