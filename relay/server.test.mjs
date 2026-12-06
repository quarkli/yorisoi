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
});
