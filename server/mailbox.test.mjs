import assert from 'node:assert/strict';
import { once } from 'node:events';
import { randomBytes } from 'node:crypto';
import { test } from 'node:test';
import { createMailboxServer } from './mailbox.mjs';

test('exact-address mailboxes keep routing and delivery capabilities separate', async (t) => {
  const setupToken = randomBytes(32).toString('base64url');
  const wakeCalls = [];
  let time = Date.now();
  const server = createMailboxServer({
    databasePath: ':memory:',
    setupToken,
    now: () => time,
    wake: async (...args) => {
      wakeCalls.push(args);
      if (args[0] === 'unreachable-device') throw new Error('push unavailable');
    },
    turn: async () => ({ iceServers: [{ urls: 'turn:example.test', username: 'temporary' }] }),
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => new Promise((resolve) => server.close(resolve)));
  const base = `http://127.0.0.1:${server.address().port}/v1/devices`;
  const request = (path, method, token, body) => fetch(base + path, {
    method,
    headers: {
      ...(token ? { authorization: `Bearer ${token}` } : {}),
      ...(body ? { 'content-type': 'application/json' } : {}),
    },
    body: body ? JSON.stringify(body) : undefined,
  });
  const provision = async () => {
    const response = await request('', 'POST', setupToken);
    assert.equal(response.status, 201);
    return response.json();
  };
  assert.equal((await request('', 'GET', setupToken)).status, 404);
  assert.equal((await request('', 'POST')).status, 404);
  const companion = await provision();
  const family = await provision();
  const devicePath = `/${companion.deviceId}`;
  const mailbox = `${devicePath}/messages`;
  const read = async () => (await request(mailbox, 'GET', companion.receiveToken)).json();
  const message = {
    id: randomBytes(16).toString('base64url'),
    envelope: Buffer.from('test envelope').toString('base64url'),
    expiresAt: time + 30000,
    notify: true,
  };
  const deliver = (body = message) => request(mailbox, 'POST', companion.sendToken, body);

  await t.test('device ID and send capability cannot access the inbox or change routing', async () => {
    assert.equal((await request(mailbox, 'GET')).status, 404);
    assert.equal((await request(mailbox, 'GET', companion.sendToken)).status, 404);
    assert.equal((await request(mailbox, 'POST', family.sendToken, message)).status, 404);
    assert.equal((await request(`${devicePath}/push`, 'PUT', companion.sendToken, { token: 'fake' })).status, 404);
    assert.equal((await request(`${devicePath}/push`, 'PUT', companion.receiveToken, { token: 'fake' })).status, 200);
  });

  await t.test('durable during reads, acknowledged explicitly, and retried without a second wake', async () => {
    const delivery = await deliver();
    assert.equal(delivery.status, 202);
    assert.deepEqual(await delivery.json(), { queued: true, wakeAccepted: true });
    assert.deepEqual(wakeCalls, [['fake', message.id, message.expiresAt]]);
    const firstRead = await read();
    assert.equal(firstRead.messages[0].envelope, message.envelope);
    assert.deepEqual(await read(), firstRead);
    await request(`${mailbox}/${message.id}`, 'DELETE', companion.receiveToken);
    assert.deepEqual(await read(), { messages: [] });
    assert.deepEqual(await (await deliver()).json(), { queued: true, duplicate: true });
    assert.equal(wakeCalls.length, 1);
  });

  await t.test('push failure leaves an envelope retrievable until its expiry', async () => {
    time += 6000;
    await request(`${devicePath}/push`, 'PUT', companion.receiveToken, { token: 'unreachable-device' });
    const next = { ...message, id: randomBytes(16).toString('base64url') };
    assert.deepEqual(await (await deliver(next)).json(), { queued: true, wakeAccepted: false });
    assert.equal((await read()).messages[0].id, next.id);
    time = next.expiresAt;
    assert.deepEqual(await read(), { messages: [] });
    assert.equal((await deliver(next)).status, 400);
  });

  await t.test('TURN credentials are issued to the owner with a cooldown', async () => {
    const endpoint = `${devicePath}/turn`;
    assert.equal((await request(endpoint, 'POST', companion.sendToken)).status, 404);
    const response = await request(endpoint, 'POST', companion.receiveToken);
    assert.equal((await response.json()).iceServers[0].username, 'temporary');
    assert.equal((await request(endpoint, 'POST', companion.receiveToken)).status, 429);
  });
});
