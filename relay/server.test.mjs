import assert from 'node:assert/strict';
import { generateKeyPairSync, randomBytes, sign } from 'node:crypto';
import { once } from 'node:events';
import { test } from 'node:test';
import { WebSocket } from 'ws';
import { createRelay } from './server.mjs';

const identity = () => {
  const { publicKey, privateKey } = generateKeyPairSync('ed25519');
  return { id: publicKey.export({ format: 'der', type: 'spki' }).subarray(-32).toString('base64url'), privateKey };
};

test('live relay only delivers to online devices and rejects claimed identities', { timeout: 5000 }, async (t) => {
  const server = createRelay();
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const endpoint = `ws://127.0.0.1:${server.address().port}/live`;
  const sockets = [];
  t.after(async () => {
    for (const socket of sockets) socket.terminate();
    await new Promise((resolve) => server.close(resolve));
  });
  const read = async (socket) => JSON.parse((await once(socket, 'message'))[0].toString());
  const connect = async (device, signingKey = device.privateKey) => {
    const socket = new WebSocket(endpoint);
    sockets.push(socket);
    const { nonce } = await read(socket);
    const result = Promise.race([read(socket), once(socket, 'close').then(([code]) => ({ code }))]);
    socket.send(JSON.stringify({
      type: 'register',
      id: device.id,
      signature: sign(null, Buffer.from(`yorisoi.relay.v1:${nonce}`), signingKey).toString('base64url'),
    }));
    return { socket, result: await result };
  };
  const family = identity();
  const companion = identity();
  const from = await connect(family);
  assert.equal(from.result.type, 'ready');
  const message = {
    type: 'relay', to: companion.id, messageId: randomBytes(16).toString('base64url'),
    expiresAt: Date.now() + 25000, envelope: 'test',
  };
  const delivery = () => {
    const ack = read(from.socket);
    from.socket.send(JSON.stringify(message));
    return ack;
  };
  assert.deepEqual(await delivery(), { type: 'delivery', messageId: message.messageId, sent: false });

  const to = await connect(companion);
  assert.deepEqual(to.result, { type: 'ready' });
  assert.equal((await connect(companion, family.privateKey)).result.code, 1008);
  const incoming = read(to.socket);
  assert.equal((await delivery()).sent, true);
  assert.deepEqual(await incoming, {
    type: 'event', from: family.id, messageId: message.messageId,
    expiresAt: message.expiresAt, envelope: message.envelope,
  });

  const parts = Array.from({ length: 12 }, (_, index) => ({
    ...message,
    messageId: randomBytes(16).toString('base64url'),
    envelope: `description-part-${index}`,
  }));
  for (const part of parts) {
    const incomingPart = read(to.socket);
    const acknowledged = read(from.socket);
    from.socket.send(JSON.stringify(part));
    assert.deepEqual(await acknowledged, {
      type: 'delivery', messageId: part.messageId, sent: true,
    });
    assert.equal((await incomingPart).envelope, part.envelope);
  }
});

test('authenticated devices receive temporary TURN configuration', { timeout: 5000 }, async (t) => {
  const expected = [{
    urls: ['stun:stun.cloudflare.com:3478', 'turns:turn.cloudflare.com:443?transport=tcp'],
    username: 'temporary', credential: 'secret',
  }];
  const server = createRelay({ turn: async () => expected });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const socket = new WebSocket(`ws://127.0.0.1:${server.address().port}/live`);
  t.after(async () => {
    socket.terminate();
    await new Promise((resolve) => server.close(resolve));
  });
  const read = async () => JSON.parse((await once(socket, 'message'))[0].toString());
  const device = identity();
  const { nonce } = await read();
  socket.send(JSON.stringify({
    type: 'register', id: device.id,
    signature: sign(null, Buffer.from(`yorisoi.relay.v1:${nonce}`), device.privateKey).toString('base64url'),
  }));
  assert.equal((await read()).type, 'ready');
  const requestId = randomBytes(16).toString('base64url');
  socket.send(JSON.stringify({ type: 'turn-request', requestId }));
  const response = await read();
  assert.equal(response.type, 'turn-credentials');
  assert.equal(response.requestId, requestId);
  assert.deepEqual(response.iceServers, expected);
  assert.ok(response.expiresAt > Date.now());
});
