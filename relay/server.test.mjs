import assert from 'node:assert/strict';
import { generateKeyPairSync, randomBytes, sign } from 'node:crypto';
import { once } from 'node:events';
import { test } from 'node:test';
import { WebSocket } from 'ws';
import { createRelay, voiceprintScores, diagnosticStage } from './server.mjs';
import { createRealtimeVoice } from './realtime_voice.mjs';
import { searchArea, searchPublicVoiceInfo, spokenText, voiceProfile } from './voice_tools.mjs';

const identity = () => {
  const { publicKey, privateKey } = generateKeyPairSync('ed25519');
  return { id: publicKey.export({ format: 'der', type: 'spki' }).subarray(-32).toString('base64url'), privateKey };
};

test('assistance forwards opaque binary only between signed matching participants', { timeout: 5000 }, async (t) => {
  const server = createRelay();
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const url = `ws://127.0.0.1:${server.address().port}`;
  const sockets = [];
  t.after(async () => {
    for (const socket of sockets) socket.terminate();
    await new Promise((resolve) => server.close(resolve));
  });
  const read = async (socket) => JSON.parse((await once(socket, 'message'))[0]);
  const send = (socket, frame) => socket.send(JSON.stringify(frame));
  const connect = async (path) => {
    const socket = new WebSocket(url + path);
    sockets.push(socket);
    return { socket, nonce: (await read(socket)).nonce };
  };
  const register = async (device, assistRelay) => {
    const { socket, nonce } = await connect('/live');
    const reply = read(socket);
    const signature = sign(null, Buffer.from(`yorisoi.relay.v1:${nonce}`), device.privateKey).toString('base64url');
    send(socket, { type: 'register', id: device.id, signature, assistRelay });
    assert.deepEqual(await reply, { type: 'ready', ...(assistRelay ? { assistRelay: 1 } : {}) });
    return socket;
  };
  const family = identity();
  const companion = identity();
  const outsider = identity();
  const [control] = await Promise.all([
    register(family, 1), register(companion, 1), register(outsider),
  ]);
  const call = randomBytes(16).toString('base64url');
  const join = async (device, peer, role) => {
    const { socket, nonce } = await connect('/assist');
    const signed = JSON.stringify(['yorisoi.assist.v1', nonce, device.id, peer.id, call, role]);
    send(socket, {
      type: 'join', id: device.id, peer: peer.id, call, role,
      signature: sign(null, Buffer.from(signed), device.privateKey).toString('base64url'),
    });
    return socket;
  };
  const display = await join(family, companion, 'family');
  const displayReady = read(display);
  const rejected = once(await join(outsider, family, 'companion'), 'close');
  assert.equal((await rejected)[0], 1008);
  const screen = await join(companion, family, 'companion');
  assert.deepEqual(await displayReady, { type: 'ready' });
  assert.deepEqual(await read(screen), { type: 'ready' });

  for (const [from, to, length] of [[display, screen, 64], [screen, display, 12032]]) {
    const received = once(to, 'message');
    const ciphertext = randomBytes(length);
    from.send(ciphertext);
    assert.deepEqual(await received, [ciphertext, true]);
  }
  const ended = Promise.all([once(screen, 'close'), once(display, 'close')]);
  const signals = Promise.all([read(screen), read(display)]);
  control.close();
  assert.deepEqual(await signals, [{ type: 'closed' }, { type: 'closed' }]);
  assert.deepEqual((await ended).map(([code]) => code), [1000, 1000]);
});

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
  assert.deepEqual(to.result, { type: 'ready', diagnostics: 1, diagnosticStages: 1 });
  const batch = randomBytes(16).toString('base64url');
  const event = { id: batch, kind: 'app_started', time: Date.now(), version: '0.8.43+65' };
  const submit = async (events) => {
    const reply = read(to.socket);
    to.socket.send(JSON.stringify({ type: 'diagnostics', batch, events }));
    return reply;
  };
  const malformed = { ...event, kind: 'stage', stage: 'unrecognized' };
  const update = {
    ...event, id: randomBytes(16).toString('base64url'), kind: 'stage', stage: 'update_check_failed',
    text: 'discard me', deviceId: 'discard me',
  };
  assert.deepEqual(await submit([malformed]), { type: 'diagnostics-ack', batch, accepted: false });
  const voiceprint = {
    ...event, id: randomBytes(16).toString('base64url'), kind: 'voiceprint',
    voiceprint: { label: 'echo', render: 71, echo: 88, user: -5, speechMs: 1200, overlap: 90,
      renderDb: -18, captureDb: -25, route: 'dock', docked: true, embedding: [0.1, 0.2] },
  };
  assert.deepEqual(await submit([event, malformed, update, voiceprint]),
    { type: 'diagnostics-ack', batch, accepted: true });
  const logged = { source: 'companion-diagnostics', device: diagnostics[0]?.device, time: event.time, version: event.version };
  assert.deepEqual(diagnostics, [
    { ...logged, kind: event.kind },
    { ...logged, kind: 'stage', stage: 'update_check_failed' },
    { ...logged, kind: 'voiceprint', voiceprint: {
      label: 'echo', render: 71, echo: 88, user: -5, speechMs: 1200, overlap: 90, renderDb: -18, captureDb: -25,
      route: 'dock', docked: true,
    } },
  ]);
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

test('heartbeat checks an authenticated connection and evicts a socket that stops answering', { timeout: 5000 }, async (t) => {
  const server = createRelay({ heartbeatInterval: 80 });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const socket = new WebSocket(`ws://127.0.0.1:${server.address().port}/live`, { autoPong: false });
  t.after(async () => {
    socket.terminate();
    await new Promise((resolve) => server.close(resolve));
  });
  const closed = once(socket, 'close');
  const read = async () => JSON.parse((await once(socket, 'message'))[0]);
  const { nonce } = await read();
  const device = identity();
  const ready = read();
  socket.send(JSON.stringify({
    type: 'register', id: device.id, heartbeat: 1,
    signature: sign(null, Buffer.from(`yorisoi.relay.v1:${nonce}`), device.privateKey).toString('base64url'),
  }));
  assert.deepEqual(await ready, { type: 'ready', heartbeat: 1 });
  const requestId = randomBytes(16).toString('base64url');
  const ack = read();
  socket.send(JSON.stringify({ type: 'heartbeat', requestId }));
  assert.deepEqual(await ack, { type: 'heartbeat-ack', requestId });
  assert.equal((await closed)[0], 1006);
});

test('the relay supplies paired families one shared status update and reports disconnects', { timeout: 5000 }, async (t) => {
  const server = createRelay();
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const endpoint = `ws://127.0.0.1:${server.address().port}/live`;
  const sockets = [];
  t.after(async () => {
    for (const socket of sockets) socket.terminate();
    await new Promise((resolve) => server.close(resolve));
  });
  const read = async (socket) => JSON.parse((await once(socket, 'message'))[0]);
  const send = (socket, frame) => socket.send(JSON.stringify(frame));
  async function connect(device, deviceStatus) {
    const socket = new WebSocket(endpoint);
    sockets.push(socket);
    const { nonce } = await read(socket);
    const ready = read(socket);
    send(socket, {
      type: 'register', id: device.id, deviceStatus,
      signature: sign(null, Buffer.from(`yorisoi.relay.v1:${nonce}`), device.privateKey).toString('base64url'),
    });
    assert.deepEqual(await ready, { type: 'ready', ...(deviceStatus ? { deviceStatus: 1 } : {}) });
    return socket;
  }
  const companion = identity();
  const family = identity();
  const anotherFamily = identity();
  const outsider = identity();
  const care = await connect(companion, 'companion');
  const first = await connect(family, 'family');
  const second = await connect(anotherFamily, 'family');
  const unpaired = await connect(outsider, 'family');
  const watch = (socket) => send(socket, { type: 'device-status-watch', companion: companion.id });
  const status = (state) => ({ type: 'device-status', companion: companion.id, state });
  let batch = randomBytes(16).toString('base64url');
  const publish = (members, first = true, last = true) =>
    send(care, { type: 'device-status-publish', batch, members, first, last });
  const checkPublished = (reply, envelope) => {
    const { validFor, ...rest } = reply;
    assert.ok(validFor > 0 && validFor <= 35000);
    assert.deepEqual(rest, { ...status('online'), batch, envelope });
  };

  let reply = read(first);
  watch(first);
  assert.deepEqual(await reply, status('offline'));
  reply = read(unpaired);
  watch(unpaired);
  assert.deepEqual(await reply, status('offline'));
  const outsiderUpdates = [];
  unpaired.on('message', (message) => outsiderUpdates.push(JSON.parse(message)));
  reply = read(first);
  publish([[family.id, 'one']], true, false);
  publish([[anotherFamily.id, 'two']], false, true);
  checkPublished(await reply, 'one');

  reply = read(second);
  watch(second);
  checkPublished(await reply, 'two');
  let update = Promise.all([read(first), read(second)]);
  batch = randomBytes(16).toString('base64url');
  publish([[family.id, 'one_busy'], [anotherFamily.id, 'two_busy']]);
  const [busyFirst, busySecond] = await update;
  checkPublished(busyFirst, 'one_busy');
  checkPublished(busySecond, 'two_busy');
  assert.deepEqual(outsiderUpdates, []);

  update = Promise.all([read(first), read(second)]);
  batch = randomBytes(16).toString('base64url');
  publish([[anotherFamily.id, 'updated']]);
  const [removed, retained] = await update;
  assert.deepEqual(removed, status('offline'));
  checkPublished(retained, 'updated');

  reply = read(second);
  care.close();
  assert.deepEqual(await reply, status('offline'));
  reply = read(second);
  await connect(companion);
  assert.deepEqual(await reply, status('legacy'));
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
      start: async (mode, offer, nickname, familyMessages) => {
        started.push({ mode, offer, nickname, familyMessages });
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
  assert.equal(companionClient.ready.realtimeVoiceActivity, 1);

  const requestId = randomBytes(16).toString('base64url');
  const start = async (socket, offer, extendedErrors = true) => {
    const reply = read(socket);
    send(socket, { type: 'voice-start', requestId, mode: 'help', offer, nickname: '阿平', familyMessages: true, extendedErrors });
    return reply;
  };
  assert.equal((await start(familyClient.socket, answer)).error, 'unavailable');
  assert.equal((await start(companionClient.socket, answer + 'm=video 9 UDP/TLS/RTP/SAVPF 96')).error, 'invalid_offer');
  const offer = answer + 'm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n' +
    'a=candidate:1 1 udp 2122260223 192.0.2.10 56789 typ host\r\n'.repeat(155);
  assert.ok(Buffer.byteLength(offer) > 8192);
  const response = await start(companionClient.socket, offer);
  assert.equal(response.answer, answer);
  assert.equal(response.greeting, '阿平，你好。');
  send(companionClient.socket, { type: 'voice-activity', requestId });
  assert.equal((await start(companionClient.socket, answer)).error, 'busy');
  assert.deepEqual(started, [{ mode: 'help', offer, nickname: '阿平', familyMessages: true }]);
  for (let starts = 1; starts < 8; starts++) {
    send(companionClient.socket, { type: 'voice-end', requestId });
    assert.equal((await start(companionClient.socket, answer)).answer, answer);
  }
  send(companionClient.socket, { type: 'voice-end', requestId });
  assert.equal((await start(companionClient.socket, answer)).error, 'rate_limited');
  const stopped = once(companionClient.socket, 'close');
  companionClient.socket.close();
  await stopped;
  assert.deepEqual(ended, Array(8).fill(id));
  const legacy = await connect(companion);
  assert.equal((await start(legacy.socket, answer, false)).error, 'busy');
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
  const result = await voice.start('help', sdp, ' 阿平 ', true);
  assert.deepEqual(result, {
    answer: sdp, callId: 'rtc_test', greeting: '阿平，你好。需要什麼幫忙的嗎？需要幫你聯絡家人嗎？',
    profileFields: 0, area: false,
  });
  assert.equal(requests[0].request.headers.Authorization, 'Bearer test-key');
  assert.equal(requests[0].request.body.get('sdp'), sdp);
  const session = JSON.parse(requests[0].request.body.get('session'));
  assert.match(session.instructions, /阿平，你好。需要什麼幫忙的嗎？/);
  assert.match(session.instructions, /先聽清楚對方需要什麼/);
  assert.equal(session.audio.output.voice, 'cedar');
  assert.match(session.instructions, /自然使用這個稱呼.*阿平/);
  assert.equal(session.model, 'gpt-realtime-2.1-mini');
  assert.equal(session.audio.output.speed, 0.92);
  assert.deepEqual(session.audio.input.turn_detection, {
    type: 'semantic_vad', eagerness: 'low', create_response: true, interrupt_response: true,
  });
  assert.deepEqual(session.tools.map((tool) => tool.name), [
    'end_conversation', 'prepare_family_message', 'send_family_sos',
  ]);
  assert.equal(session.audio.input.transcription.language, 'zh');
  assert.deepEqual(session.tools[1].parameters.required, ['summary']);
  await voice.stop(result.callId);
  assert.match(requests[1].url, /\/rtc_test\/hangup$/);
  const chat = await voice.start('question', sdp, '亂\n碼');
  assert.equal(chat.greeting, '有什麼問題，還是想聊聊天呢？');
  const olderClient = JSON.parse(requests[2].request.body.get('session'));
  assert.deepEqual(olderClient.tools.map((tool) => tool.name), ['end_conversation']);
  assert.equal(olderClient.audio.output.voice, 'marin');
  assert.equal(olderClient.audio.input.transcription.language, 'zh');
});

test('companion profile and detail display are opt-in session additions', async () => {
  const sessions = [];
  const sdp = 'v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n';
  const voice = createRealtimeVoice('test-key', {
    fetcher: async (_url, request) => {
      sessions.push(JSON.parse(request.body.get('session')));
      return new Response(sdp, { headers: { Location: '/v1/realtime/calls/rtc_test' } });
    },
  });
  await voice.start('question', sdp, '', false, '2026-12-14T09:00:00', {
    profile: { name: '王美玲', gender: 'female', address: '台北市大安區和平東路一段 1 號', phone: '02-2345-6789' },
    details: true,
  });
  assert.match(sessions[0].instructions, /王美玲.*女性.*大安區.*02-2345-6789/);
  assert.match(sessions[0].instructions, /住在台北市大安區和平東路一段.*不必再問地點.*和平東路一段附近/);
  assert.match(sessions[0].instructions, /明確提到其他地點.*不要說明那裡離住處遠近/);
  assert.match(sessions[0].instructions, /2026-12-14T09:00:00（星期一）/);
  assert.equal(sessions[0].audio.input.noise_reduction, undefined);
  assert.match(sessions[0].instructions, /show_details/);
  assert.equal(sessions[0].tools.at(-1).name, 'show_details');
  assert.match(sessions[0].tools.find((tool) => tool.name === 'voice_search').description,
    /台北市大安區和平東路一段.*不要問對方在哪裡/);
  assert.deepEqual(sessions[0].tools.at(-1).parameters.properties.items.items.properties.kind.enum,
    ['phone', 'address', 'person', 'place', 'business']);
  await voice.start('question', sdp, '', false, '2026-12-14T09:00:00');
  assert.doesNotMatch(sessions[1].instructions, /個人資料|show_details/);
  assert.doesNotMatch(sessions[1].instructions, /聲紋/);
  await voice.start('help', sdp, '', false, undefined, { speakers: true });
  assert.match(sessions[2].instructions, /聲紋辨識說話者.*系統訊息/);
  assert.match(sessions[2].instructions, /未登錄的聲音.*不要主動說出長輩的住址/);
  assert.doesNotMatch(sessions[1].tools.find((tool) => tool.name === 'voice_search').description, /住在/);
  assert.equal(sessions[1].tools.some((tool) => tool.name === 'show_details'), false);
});

test('companion profile keeps only short plain fields', () => {
  assert.deepEqual(voiceProfile({ name: ' 阿平 ', gender: 'male', phone: '02 2345 6789' }),
    { 姓名: '阿平', 性別: '男性', 住家電話: '02 2345 6789' });
  assert.deepEqual(voiceProfile({
    mobile: '0912-345-678', spouse: '林秀英', spouseNickname: '阿英', interests: '園藝、聽老歌',
    diet: '少鹽、不吃牛', health: '高血壓', medication: '早上一顆降血壓藥',
    contacts: [
      { name: '王小明', relation: '兒子', phone: '0911-111-111' },
      { name: '', relation: '女兒', phone: '0922' },
      { name: '王小美', phone: 'not a phone' },
      ...Array.from({ length: 10 }, (_, i) => ({ name: '親友' + i })),
    ],
  }), {
    手機: '0912-345-678', 配偶: '林秀英', 配偶暱稱: '阿英', 興趣: '園藝、聽老歌',
    家人與聯絡人: [
      { 姓名: '王小明', 關係: '兒子', 電話: '0911-111-111' },
      { 姓名: '王小美' },
      ...Array.from({ length: 6 }, (_, i) => ({ 姓名: '親友' + i })),
    ],
    飲食習慣: '少鹽、不吃牛', 健康備註: '高血壓', 用藥備註: '早上一顆降血壓藥',
  });
  assert.equal(voiceProfile({ name: '亂\n碼', gender: 'other', phone: 'call me', address: 'x'.repeat(81) }), undefined);
  assert.equal(voiceProfile('王美玲'), undefined);
  assert.equal(voiceProfile([]), undefined);
});

test('nearby searches default to the companion district only', async () => {
  assert.deepEqual(searchArea('106台北市大安區和平東路一段 1 巷 2 號'),
    { city: '台北市', district: '大安區', road: '和平東路一段', label: '台北市大安區和平東路一段' });
  assert.deepEqual(searchArea('台灣省新竹縣竹北市光明六路 10 號'),
    { city: '新竹縣', district: '竹北市', road: '光明六路', label: '新竹縣竹北市光明六路' });
  assert.deepEqual(searchArea('高雄市前鎮區'),
    { city: '高雄市', district: '前鎮區', road: undefined, label: '高雄市前鎮區' });
  assert.equal(searchArea('在家裡'), undefined);
  assert.equal(searchArea('台北市\n大安區'), undefined);
  let body;
  await searchPublicVoiceInfo('key', '附近的牙科', false, {
    area: searchArea('台北市大安區和平東路一段 1 號'),
    fetcher: async (_url, options) => {
      body = JSON.parse(options.body);
      return Response.json({ status: 'completed', output: [
        { type: 'message', content: [{ type: 'output_text', text: '附近有牙醫。', annotations: [] }] },
      ] });
    },
  });
  assert.deepEqual(body.tools[0].user_location,
    { type: 'approximate', country: 'TW', timezone: 'Asia/Taipei', city: '大安區', region: '台北市' });
  assert.match(body.instructions, /住在台北市大安區和平東路一段.*為中心.*兩公里內.*不要擴大到整個台北市/);
  assert.doesNotMatch(body.instructions, /1 號|巷/);
  assert.match(body.instructions, /指定地點.*不要提到使用者住處/);
});

test('session timing joins provider and device without copying arbitrary data', { timeout: 5000 }, async (t) => {
  const device = identity();
  const entries = [];
  const voice = {
    start: async () => ({ answer: 'v=0\n', callId: 'call', greeting: '你好' }),
    stop: async () => {},
    search: async (query, phone) => ({ status: 'ok', text: query, sources: phone ? [] : undefined }),
  };
  const server = createRelay({
    voice, voiceDevices: new Set([device.id]), logDiagnostic: (line) => entries.push(JSON.parse(line)),
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const socket = new WebSocket(`ws://127.0.0.1:${server.address().port}/live`);
  t.after(async () => {
    socket.terminate();
    await new Promise((resolve) => server.close(resolve));
  });
  const read = async () => JSON.parse((await once(socket, 'message'))[0]);
  const exchange = async (frame) => {
    const next = read();
    socket.send(JSON.stringify(frame));
    return next;
  };
  const { nonce } = await read();
  const ready = await exchange({
    type: 'register', id: device.id, deviceStatus: 'companion', sessionTiming: 1,
    signature: sign(null, Buffer.from(`yorisoi.relay.v1:${nonce}`), device.privateKey).toString('base64url'),
  });
  assert.equal(ready.sessionTiming, 1);
  assert.equal(ready.voiceTools, 1);
  const requestId = randomBytes(16).toString('base64url');
  const queryId = randomBytes(16).toString('base64url');
  assert.equal((await exchange({
    type: 'voice-start', requestId, mode: 'question', offer: 'v=0\nm=audio 9 RTP/SAVPF 111\n',
    localTime: '2026-12-14T09:00:00.000',
  })).answer, 'v=0\n');
  assert.equal((await exchange({
    type: 'voice-search', requestId, queryId, query: '公開機關電話', phone: true,
  })).result.status, 'ok');
  const frame = {
    type: 'session-timing', requestId, feature: 'voice', transport: 'webrtc',
    version: '0.8.75+97', outcome: 'connected', elapsedMs: 30,
    stages: { ice_ready: 20, listening: 30, private: 'never recorded' },
    audio: 'never recorded', nickname: 'never recorded',
  };
  socket.send(JSON.stringify({ ...frame, elapsedMs: -1 }));
  socket.send(JSON.stringify(frame));
  assert.equal((await exchange({ type: 'heartbeat', requestId })).type, 'heartbeat-ack');
  assert.equal(entries.length, 4);
  assert.deepEqual(entries[0], { source: 'realtime-voice', kind: 'profile', profileFields: 0, area: false });
  assert.equal(entries[1].source, 'session-timing-provider');
  assert.deepEqual(Object.keys(entries[2]).sort(), ['elapsedMs', 'kind', 'outcome', 'source']);
  assert.equal(entries[2].source, 'voice-search');
  assert.equal(entries[2].outcome, 'ok');
  assert.deepEqual(entries[3], {
    source: 'session-timing', requestId, role: 'companion', feature: 'voice',
    transport: 'webrtc', version: '0.8.75+97', outcome: 'connected', elapsedMs: 30,
    stages: { ice_ready: 20, listening: 30 },
  });
});

test('voice searches require public source citations', async () => {
  let input;
  const voice = createRealtimeVoice('test', {
    fetcher: async (_url, options) => {
      input = JSON.parse(options.body);
      return Response.json({
        status: 'completed',
        output: [{
          type: 'message',
          content: [{
            type: 'output_text',
            text: '官方機關電話是 02-1234-5678。',
            annotations: [
              { type: 'url_citation', title: '官方機關', url: 'https://example.gov.tw/contact' },
              { type: 'url_citation', title: '錯誤來源', url: 'javascript:void(0)' },
            ],
          }],
        }],
      });
    },
  });
  const result = await voice.search('官方機關電話', true);
  assert.equal(input.store, false);
  assert.equal(input.tools[0].type, 'web_search');
  assert.deepEqual(result.sources, [{ title: '官方機關', url: 'https://example.gov.tw/contact' }]);
  assert.equal(result.status, 'ok');
});

test('voice search retries a denied model and uses Taiwan search settings', async () => {
  const requests = [];
  const voice = createRealtimeVoice('test', {
    fetcher: async (_url, options) => {
      requests.push(JSON.parse(options.body));
      if (requests.length === 1) return new Response('', { status: 404 });
      return Response.json({
        status: 'completed',
        output: [{ type: 'message', content: [{
          type: 'output_text', text: '台灣今日消息。',
          annotations: [{ type: 'url_citation', url: 'https://example.gov.tw/news', title: '消息來源' }],
        }] }],
      });
    },
  });
  assert.equal((await voice.search('今天國內大事', false)).status, 'ok');
  assert.deepEqual(requests.map((r) => r.model), ['gpt-6.1-terra', 'gpt-6.3-astra']);
  assert.deepEqual(requests[0].tools[0].user_location, {
    type: 'approximate', country: 'TW', timezone: 'Asia/Taipei',
  });
  assert.equal(requests[0].tool_choice, 'required');
});

test('voice search answers are cleaned for speech and tolerate missing citations', async () => {
  const reply = (status, text, annotations = []) => Response.json({
    status, output: [{ type: 'message', content: [{ type: 'output_text', text, annotations }] }],
  });
  const answers = [
    reply('completed', '今日台灣頭條是颱風消息（[中央社](https://www.cna.com.tw/news/1)）。詳見 https://example.tw/a'),
    reply('incomplete', '台北今天有展覽活動。'),
    reply('completed', '電話是 02-1234-5678。'),
    reply('incomplete', ''),
  ];
  const voice = createRealtimeVoice('test', { fetcher: async () => answers.shift() });
  const news = await voice.search('今天台灣新聞', false);
  assert.equal(news.status, 'ok');
  assert.equal(news.text, '今日台灣頭條是颱風消息。詳見');
  assert.deepEqual(news.sources, []);
  assert.equal((await voice.search('台北活動', false)).text, '台北今天有展覽活動。');
  assert.deepEqual(await voice.search('某餐廳電話', true), { status: 'not_found', detail: 'no_citation' });
  assert.deepEqual(await voice.search('空白', false), { status: 'unavailable', detail: 'incomplete' });
});

test('voice search uses configured models and falls back on a rejected model name', async () => {
  const models = [];
  const voice = createRealtimeVoice('test', {
    searchModels: ['first-model', 'second-model'],
    fetcher: async (_url, options) => {
      models.push(JSON.parse(options.body).model);
      return models.length < 3 ? new Response('', { status: 400 }) : Response.json({
        status: 'completed',
        output: [{ type: 'message', content: [{ type: 'output_text', text: '查到了。', annotations: [] }] }],
      });
    },
  });
  assert.equal((await voice.search('問題', false)).status, 'ok');
  assert.deepEqual(models, ['first-model', 'first-model', 'second-model']);
});

test('voice search retries without optional tuning and reports only the error code', async () => {
  const bodies = [];
  const voice = createRealtimeVoice('test', {
    searchModels: ['only-model'],
    fetcher: async (_url, options) => {
      bodies.push(JSON.parse(options.body));
      return bodies.length === 1 ? Response.json({
        error: { message: 'secret detail', code: 'unsupported_parameter', param: 'tool_choice' },
      }, { status: 400 }) : Response.json({
        status: 'completed',
        output: [{ type: 'message', content: [{ type: 'output_text', text: '查到了。', annotations: [] }] }],
      });
    },
  });
  assert.equal((await voice.search('問題', false)).status, 'ok');
  assert.equal(bodies[0].tool_choice, 'required');
  assert.equal(bodies[1].tool_choice, undefined);
  assert.equal(bodies[1].reasoning, undefined);
  assert.equal(bodies[1].tools[0].type, 'web_search');

  const failing = createRealtimeVoice('test', {
    searchModels: ['only-model'],
    fetcher: async () => Response.json({
      error: { message: 'secret detail', code: 'model_not_found', param: null },
    }, { status: 404 }),
  });
  assert.deepEqual(await failing.search('問題', false),
    { status: 'unavailable', providerStatus: 404, providerError: 'model_not_found' });
});

test('spoken search text drops links and markdown', () => {
  assert.equal(spokenText('**重點** [來源](https://a.tw) 與 (https://b.tw)'), '重點 來源 與');
});

test('acknowledging devices get lost events again after a stale socket is dropped', { timeout: 8000 }, async (t) => {
  const server = createRelay({ ackTimeout: 150, probeTimeout: 200 });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const endpoint = `ws://127.0.0.1:${server.address().port}/live`;
  const sockets = [];
  t.after(async () => {
    for (const socket of sockets) socket.terminate();
    await new Promise((resolve) => server.close(resolve));
  });
  const inbox = new Map();
  const next = (socket, type) => new Promise((resolve) => {
    const queue = inbox.get(socket);
    const index = queue.frames.findIndex((frame) => frame.type === type);
    if (index >= 0) return resolve(queue.frames.splice(index, 1)[0]);
    queue.waiters.push({ type, resolve });
  });
  const connect = async (device, ack) => {
    const socket = new WebSocket(endpoint);
    sockets.push(socket);
    const queue = { frames: [], waiters: [] };
    inbox.set(socket, queue);
    socket.on('message', (raw) => {
      const frame = JSON.parse(raw.toString());
      const waiter = queue.waiters.findIndex((entry) => entry.type === frame.type);
      if (waiter >= 0) queue.waiters.splice(waiter, 1)[0].resolve(frame);
      else queue.frames.push(frame);
    });
    const { nonce } = await next(socket, 'challenge');
    socket.send(JSON.stringify({
      type: 'register', id: device.id, ...(ack ? { ack: 1 } : {}),
      signature: sign(null, Buffer.from(`yorisoi.relay.v1:${nonce}`), device.privateKey).toString('base64url'),
    }));
    const ready = await next(socket, 'ready');
    assert.equal(ready.ack, ack ? 1 : undefined);
    return socket;
  };
  const relay = (from, to) => {
    const message = {
      type: 'relay', to: to.id, messageId: randomBytes(16).toString('base64url'),
      expiresAt: Date.now() + 25000, envelope: 'sealed',
    };
    from.send(JSON.stringify(message));
    return message;
  };
  const family = identity();
  const companion = identity();
  const sender = await connect(family, true);
  let tablet = await connect(companion, true);

  // Confirmed delivery.
  const first = relay(sender, companion);
  assert.deepEqual(await next(sender, 'delivery'), { type: 'delivery', messageId: first.messageId, sent: true });
  assert.equal((await next(tablet, 'event')).messageId, first.messageId);
  tablet.send(JSON.stringify({ type: 'ack', messageId: first.messageId }));
  assert.deepEqual(await next(sender, 'delivered'), { type: 'delivered', messageId: first.messageId });

  // A socket that stops answering: the sender hears it is pending, the relay drops
  // the socket, and the event arrives again once the tablet registers anew.
  tablet._socket.pause();
  const lost = relay(sender, companion);
  assert.equal((await next(sender, 'delivery')).sent, true);
  assert.deepEqual(await next(sender, 'delivery-pending'), { type: 'delivery-pending', messageId: lost.messageId });
  const dropped = once(tablet, 'close');
  await new Promise((resolve) => setTimeout(resolve, 400));
  tablet._socket.resume(); // Reads what the relay sent, then the end of the dropped connection.
  await dropped;
  tablet = await connect(companion, true);
  assert.equal((await next(tablet, 'event')).messageId, lost.messageId);
  tablet.send(JSON.stringify({ type: 'ack', messageId: lost.messageId }));
  assert.deepEqual(await next(sender, 'delivered'), { type: 'delivered', messageId: lost.messageId });

  // Sent while the tablet is away: queued, then delivered on its return.
  tablet.close();
  await once(tablet, 'close');
  const away = relay(sender, companion);
  assert.deepEqual(await next(sender, 'delivery'), { type: 'delivery', messageId: away.messageId, sent: false, queued: true });
  tablet = await connect(companion, true);
  assert.equal((await next(tablet, 'event')).messageId, away.messageId);

  // An older app that cannot acknowledge gets neither tracking nor resends.
  tablet.close();
  await once(tablet, 'close');
  const older = await connect(identity(), false);
  const plain = relay(older, companion);
  assert.deepEqual(await next(older, 'delivery'), { type: 'delivery', messageId: plain.messageId, sent: false });
});

test('the native watchdog can report a rollback without signing', { timeout: 5000 }, async (t) => {
  const logged = [];
  const server = createRelay({ logDiagnostic: (entry) => logged.push(JSON.parse(entry)) });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => new Promise((resolve) => server.close(resolve)));
  const url = `http://127.0.0.1:${server.address().port}/update-report`;
  const post = (body) => fetch(url, { method: 'POST', body: JSON.stringify(body) }).then((r) => r.status);
  assert.equal(await post({
    device: '0123456789abcdef', event: 'rollback_started', reason: 'relay_not_ready',
    from: 121, to: 123, rescue: 124, version: '0.9.1+123',
  }), 200);
  assert.deepEqual(logged, [{
    source: 'update-watchdog', device: '0123456789abcdef', event: 'rollback_started', to: 123,
    reason: 'relay_not_ready', from: 121, rescue: 124, version: '0.9.1+123',
  }]);
  assert.equal(await post({ device: 'nothex', event: 'rollback_started', to: 1 }), 400);
  assert.equal(await post({ device: '0123456789abcdef', event: 'anything', to: 1 }), 400);
  assert.equal(logged.length, 1);
  // Behind the hosting proxy each device is told apart by its forwarded address.
  const from = (ip) => fetch(url, {
    method: 'POST', headers: { 'X-Forwarded-For': `${ip}, 10.0.0.1` },
    body: JSON.stringify({ device: '0123456789abcdef', event: 'restart_relay_offline', to: 129 }),
  }).then((r) => r.status);
  for (let i = 0; i < 12; i++) assert.equal(await from('198.51.100.7'), 200);
  assert.equal(await from('198.51.100.7'), 429);
  assert.equal(await from('198.51.100.8'), 200);
});

test('voiceprint diagnostics keep only bounded scores', () => {
  assert.equal(voiceprintScores(null), null);
  assert.equal(voiceprintScores({ label: 'speaker-name' }), null);
  assert.deepEqual(voiceprintScores({
    label: 'turn', render: 101, user: 3.5, spread: -40, speechMs: -1, overlap: 0,
    route: 'kitchen', docked: 'yes', model: false, transcript: 'discard me',
    enrolled: 62, margin: 30, role: 'elder', name: '老爹', adapted: true,
  }), { label: 'turn', spread: -40, enrolled: 62, margin: 30, overlap: 0, model: false, adapted: true, role: 'elder' });
  assert.deepEqual(voiceprintScores({
    label: 'identify', enrolled: 41, margin: 22, session: 70, speechMs: 1800, matched: true, role: 'family', name: '小美',
  }), { label: 'identify', enrolled: 41, margin: 22, session: 70, speechMs: 1800, matched: true, role: 'family' });
});

test('care mode probe stages are kept by pattern', () => {
  assert.equal(diagnosticStage('wifi_probe_try_switch_switch_kx_pressed'), true);
  assert.equal(diagnosticStage('background_probe_try_hidden_pressed'), false);
  assert.equal(diagnosticStage('wifi_reconnect_toggled'), true);
  assert.equal(diagnosticStage('wifi_probe_Home Wi-Fi name'), false);
  assert.equal(diagnosticStage('other_probe_x'), false);
  assert.equal(diagnosticStage(7), false);
});
