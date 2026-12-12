import assert from 'node:assert/strict';
import { generateKeyPairSync, randomBytes, sign } from 'node:crypto';
import { once } from 'node:events';
import { test } from 'node:test';
import { WebSocket } from 'ws';
import { createRelay } from './server.mjs';
import { createRealtimeVoice } from './realtime_voice.mjs';

const identity = () => {
  const { publicKey, privateKey } = generateKeyPairSync('ed25519');
  return { id: publicKey.export({ format: 'der', type: 'spki' }).subarray(-32).toString('base64url'), privateKey };
};

test('live relay only delivers to online devices and rejects claimed identities', { timeout: 5000 }, async (t) => {
  const diagnostics = [];
  const server = createRelay({ logDiagnostic: (entry) => diagnostics.push(JSON.parse(entry)) });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const endpoint = `ws://127.0.0.1:${server.address().port}/live`;
  const sockets = [];
  t.after(async () => {
    for (const socket of sockets) socket.terminate();
    await new Promise((resolve) => server.close(resolve));
  });
  const read = async (socket) => JSON.parse((await once(socket, 'message'))[0].toString());
  const connect = async (device, signingKey = device.privateKey, diagnostics = 0) => {
    const socket = new WebSocket(endpoint);
    sockets.push(socket);
    const { nonce } = await read(socket);
    const result = Promise.race([read(socket), once(socket, 'close').then(([code]) => ({ code }))]);
    socket.send(JSON.stringify({
      type: 'register',
      id: device.id,
      ...(diagnostics ? { diagnostics } : {}),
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

  const to = await connect(companion, companion.privateKey, 1);
  assert.deepEqual(to.result, { type: 'ready', diagnostics: 1 });
  const batch = randomBytes(16).toString('base64url');
  const event = { id: batch, kind: 'app_started', time: Date.now(), version: '0.8.43+65' };
  const submit = async (kind) => {
    const reply = read(to.socket);
    to.socket.send(JSON.stringify({ type: 'diagnostics', batch, events: [{ ...event, kind, text: 'discard me' }] }));
    return reply;
  };
  assert.deepEqual(await submit('made_up'), { type: 'diagnostics-ack', batch, accepted: false });
  assert.deepEqual(await submit(event.kind), { type: 'diagnostics-ack', batch, accepted: true });
  assert.deepEqual(diagnostics, [{ source: 'companion-diagnostics', device: diagnostics[0]?.device, kind: event.kind, time: event.time, version: event.version }]);
  assert.match(diagnostics[0].device, /^[a-f0-9]{16}$/);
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

test('only an authorized identity can start and stop an audio-only Realtime session', { timeout: 5000 }, async (t) => {
  const companion = identity();
  const family = identity();
  const started = [];
  const ended = [];
  const answer = 'v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n';
  const id = 'rtc_test';
  const server = createRelay({
    voiceDevices: new Set([companion.id]),
    voice: {
      start: async (mode, offer, nickname) => {
        started.push({ mode, offer, nickname });
        return { answer, callId: id, greeting: '阿平，你好。' };
      },
      stop: async (callId) => ended.push(callId),
    },
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const sockets = [];
  t.after(async () => {
    for (const socket of sockets) socket.terminate();
    await new Promise((resolve) => server.close(resolve));
  });
  const read = async (socket) => JSON.parse((await once(socket, 'message'))[0]);
  const send = (socket, message) => socket.send(JSON.stringify(message));
  const connect = async (device) => {
    const socket = new WebSocket(`ws://127.0.0.1:${server.address().port}/live`);
    sockets.push(socket);
    const { nonce } = await read(socket);
    const ready = read(socket);
    send(socket, {
      type: 'register',
      id: device.id,
      signature: sign(null, Buffer.from(`yorisoi.relay.v1:${nonce}`), device.privateKey).toString('base64url'),
    });
    return { socket, ready: await ready };
  };
  const familyClient = await connect(family);
  const companionClient = await connect(companion);
  assert.equal(familyClient.ready.realtimeVoice, undefined);
  assert.equal(companionClient.ready.realtimeVoice, 1);

  const requestId = randomBytes(16).toString('base64url');
  const start = async (socket, offer) => {
    const reply = read(socket);
    send(socket, { type: 'voice-start', requestId, mode: 'help', offer, nickname: '阿平' });
    return reply;
  };
  assert.equal((await start(familyClient.socket, answer)).answer, null);
  assert.equal((await start(companionClient.socket, answer + 'm=video 9 UDP/TLS/RTP/SAVPF 96')).answer, null);
  const response = await start(companionClient.socket, answer);
  assert.equal(response.answer, answer);
  assert.equal(response.greeting, '阿平，你好。');
  assert.equal((await start(companionClient.socket, answer)).answer, null);
  assert.deepEqual(started, [{ mode: 'help', offer: answer, nickname: '阿平' }]);
  send(companionClient.socket, { type: 'voice-end', requestId });
  const stopped = once(companionClient.socket, 'close');
  companionClient.socket.close();
  await stopped;
  assert.deepEqual(ended, [id]);
});

test('Realtime provider sends session SDP and configuration in multipart', async () => {
  const requests = [];
  const sdp = 'v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n';
  const voice = createRealtimeVoice('test-key', {
    fetcher: async (url, request) => {
      requests.push({ url, request });
      return new Response(url.endsWith('/hangup') ? null : sdp, {
        headers: { Location: '/v1/realtime/calls/rtc_test' },
      });
    },
  });
  const result = await voice.start('help', sdp, ' 阿平 ');
  assert.deepEqual(result, {
    answer: sdp, callId: 'rtc_test', greeting: '阿平，你好。需要什麼幫忙的嗎？需要幫你聯絡家人嗎？',
  });
  assert.equal(requests[0].request.headers.Authorization, 'Bearer test-key');
  assert.equal(requests[0].request.body.get('sdp'), sdp);
  const session = JSON.parse(requests[0].request.body.get('session'));
  assert.match(session.instructions, /需要幫你聯絡家人嗎/);
  assert.match(session.instructions, /自然使用這個稱呼.*阿平/);
  assert.equal(session.model, 'gpt-realtime-2.1-mini');
  assert.equal(session.audio.output.speed, 0.85);
  assert.deepEqual(session.audio.input.turn_detection, {
    type: 'semantic_vad', eagerness: 'low', create_response: true, interrupt_response: true,
  });
  assert.equal(session.tools[0].name, 'end_conversation');
  await voice.stop(result.callId);
  assert.match(requests[1].url, /\/rtc_test\/hangup$/);
  const chat = await voice.start('question', sdp, '亂\n碼');
  assert.equal(chat.greeting, '有什麼問題，還是想聊聊天呢？');
});
