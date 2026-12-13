import { createHash, createPublicKey, randomBytes, verify } from 'node:crypto';
import { createServer } from 'node:http';
import { fileURLToPath } from 'node:url';
import { WebSocket, WebSocketServer } from 'ws';
import { createRealtimeVoice, RealtimeProviderError } from './realtime_voice.mjs';
import { createDeviceStatus } from './device_status.mjs';
import { createAssistRelay } from './assist.mjs';

const idPattern = /^[A-Za-z0-9_-]{43}$/;
const messagePattern = /^[A-Za-z0-9_-]{22}$/;
const ed25519Prefix = Buffer.from('302a300506032b6570032100', 'hex');
const maxVoiceOfferBytes = 16 * 1024;
const voiceStartWindow = 10 * 60 * 1000;
const maxVoiceStarts = 8;

function verifyIdentity(id, payload, signature) {
  if (typeof signature !== 'string' || !/^[A-Za-z0-9_-]{86}$/.test(signature)) return false;
  const bytes = Buffer.from(id, 'base64url');
  if (bytes.toString('base64url') !== id) return false;
  const key = createPublicKey({
    key: Buffer.concat([ed25519Prefix, bytes]), format: 'der', type: 'spki',
  });
  return verify(null, Buffer.from(payload), key, Buffer.from(signature, 'base64url'));
}

const diagnosticKinds = new Set([
  'app_started', 'app_restarted', 'app_updated', 'flutter_error', 'dart_error',
  'settings_error', 'relay_error', 'relay_connect_failed', 'relay_disconnected',
  'call_error', 'assist_error', 'process_crash', 'process_anr',
  'process_low_memory', 'process_signaled',
]);
const diagnosticStages = new Set([
  'launcher_reload_requested', 'launcher_ready', 'launcher_recovery',
  'standby_started', 'standby_engine_failed', 'standby_stopped',
  'update_check_requested', 'update_check_started', 'update_check_current', 'update_check_found',
  'update_check_failed', 'update_download_started', 'update_download_failed', 'update_apk_rejected',
  'install_submitted', 'install_confirmation_required', 'installer_success', 'installer_failed', 'package_replaced',
  'anr_download_query', 'anr_work_manager', 'anr_exit_history', 'anr_android_binder', 'anr_flutter', 'anr_unclassified',
  'relay_ready', 'settings_loaded', 'call_invite_received', 'call_media_connected', 'call_ended',
  'call_teardown_started', 'call_teardown_slow', 'call_teardown_failed', 'call_teardown_finished',
  'call_camera_releasing', 'call_camera_released', 'call_end_not_delivered',
  'assist_invite_received', 'assist_wss_ready', 'assist_webrtc_ready', 'assist_first_frame', 'assist_ended',
  'voice_prepare', 'voice_offer_ready', 'voice_answer_received', 'voice_listening', 'voice_disconnected',
  'help_queued', 'help_delivery_confirmed', 'help_queue_failed',
]);
const voiceDiagnosticCodes = new Set([
  'response_conflict', 'response_cancel_not_active', 'rate_limited', 'session_expired',
  'insufficient_quota', 'invalid_request', 'provider_error', 'unknown_error',
]);

export function createRelay({
  turn, voice, voiceDevices = new Set(), logDiagnostic = console.log,
  heartbeatInterval = 30000,
} = {}) {
  const online = new Map();
  const assist = createAssistRelay(online, verifyIdentity);
  const send = (target, frame) => {
    if (target?.readyState !== WebSocket.OPEN || target.bufferedAmount > 65536) return false;
    target.send(JSON.stringify(frame));
    return true;
  };
  const deviceStatus = createDeviceStatus(online, send);
  const voiceStarts = new Map();
  const diagnosticSeen = new Map();
  let diagnosticWindow = 0;
  let diagnosticCount = 0;
  const server = createServer((request, response) => {
    const healthy = request.method === 'GET' && request.url === '/health';
    response.writeHead(healthy ? 200 : 404, { 'Content-Type': 'application/json' });
    response.end(JSON.stringify({
      ok: healthy,
      ...(healthy ? { service: 'yorisoi-relay', protocol: 2, deviceStatus: 1, assistRelay: 1, diagnosticStages: 1 } : {}),
    }));
  });
  const sockets = new WebSocketServer({ noServer: true, maxPayload: 20 * 1024 });
  server.on('upgrade', (request, socket, head) => {
    const target = request.url === '/live' ? sockets : request.url === '/assist' ? assist.sockets : null;
    if (!target) return socket.destroy();
    target.handleUpgrade(request, socket, head, (ws) => target.emit('connection', ws, request));
  });
  const awaitingPong = new Set();
  const heartbeat = setInterval(() => {
    for (const socket of online.values()) {
      if (socket.readyState !== WebSocket.OPEN) continue;
      if (awaitingPong.has(socket)) {
        socket.terminate();
      } else {
        awaitingPong.add(socket);
        socket.ping();
      }
    }
  }, heartbeatInterval);
  heartbeat.unref();
  server.on('close', () => clearInterval(heartbeat));

  sockets.on('connection', (socket) => {
    let id;
    let statusRole;
    let count = 0;
    let statusFrames = 0;
    let lastDiagnostic = 0;
    let voiceSession;
    const endVoice = async (session) => {
      if (voiceSession === session) voiceSession = undefined;
      clearTimeout(session?.timer);
      if (session?.callId) {
        try { await voice.stop(session.callId); } catch { /* The client also closes media. */ }
      }
    };
    const keepVoiceActive = (session) => {
      clearTimeout(session.timer);
      session.timer = setTimeout(() => void endVoice(session), 3 * 60 * 1000);
    };
    let windowStart = Date.now();
    const nonce = randomBytes(32).toString('base64url');
    const deadline = setTimeout(() => socket.close(1008), 5000);
    send(socket, { type: 'challenge', nonce });
    socket.on('error', () => socket.terminate());
    socket.on('pong', () => awaitingPong.delete(socket));
    socket.on('close', () => {
      clearTimeout(deadline);
      awaitingPong.delete(socket);
      if (online.get(id) === socket) online.delete(id);
      assist.controlClosed(id, socket);
      deviceStatus.disconnected(socket, id);
      if (voiceSession) void endVoice(voiceSession);
    });
    socket.on('message', async (data, binary) => {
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
        if (type !== 'register' || typeof requested !== 'string' || !idPattern.test(requested) ||
            !verifyIdentity(requested, `yorisoi.relay.v1:${nonce}`, signature)) {
          return socket.close(1008);
        }
        clearTimeout(deadline);
        id = requested;
        online.get(id)?.close(1000);
        online.set(id, socket);
        if (frame.deviceStatus === 'family' || frame.deviceStatus === 'companion') {
          statusRole = frame.deviceStatus;
        }
        deviceStatus.registered(socket, id, statusRole);
        return send(socket, {
          type: 'ready',
          ...(frame.heartbeat === 1 ? { heartbeat: 1 } : {}),
          ...(frame.diagnostics === 1 ? { diagnostics: 1, diagnosticStages: 1 } : {}),
          ...(statusRole ? { deviceStatus: 1 } : {}),
          ...(frame.assistRelay === 1 ? { assistRelay: 1 } : {}),
          ...(voice && voiceDevices.has(id) ? { realtimeVoice: 1, realtimeVoiceActivity: 1 } : {}),
        });
      }
      if (online.get(id) !== socket) return;

      const now = Date.now();
      if (now - windowStart >= 10000) {
        windowStart = now;
        count = 0;
        statusFrames = 0;
      }
      if (frame.type === 'device-status-publish' && statusRole === 'companion') {
        if (++statusFrames > 128) return socket.close(1008);
        return deviceStatus.publish(socket, id, frame);
      }
      if (++count > 20) return socket.close(1008);
      if (frame.type === 'heartbeat' && messagePattern.test(frame.requestId ?? '')) {
        send(socket, { type: 'heartbeat-ack', requestId: frame.requestId });
        if (statusRole === 'family') deviceStatus.refresh(socket);
        return;
      }
      if (frame.type === 'device-status-watch' && statusRole === 'family') {
        return deviceStatus.watch(socket, id, frame.companion);
      }
      if (frame.type === 'diagnostics') {
        const { batch, events } = frame;
        if (typeof batch !== 'string' || !messagePattern.test(batch)) return;
        const ack = (accepted) => send(socket, { type: 'diagnostics-ack', batch, accepted });
        if (now - diagnosticWindow >= 60000) {
          diagnosticWindow = now;
          diagnosticCount = 0;
        }
        if (now - lastDiagnostic < 15000 || diagnosticCount >= 60 ||
            !Array.isArray(events) || events.length < 1 || events.length > 20) return ack(false);
        const valid = events.filter((event) => event && typeof event.id === 'string' &&
              messagePattern.test(event.id) && (diagnosticKinds.has(event.kind) ||
                (event.kind === 'stage' && diagnosticStages.has(event.stage))) &&
              Number.isSafeInteger(event.time) && event.time > 0 && event.time <= now + 86400000 &&
              typeof event.version === 'string' &&
              /^(?:unknown|[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}\+[0-9]{1,9})$/.test(event.version));
        if (valid.length === 0) return ack(false);
        lastDiagnostic = now;
        diagnosticCount++;
        const device = createHash('sha256').update(id).digest('hex').slice(0, 16);
        for (const { id: eventId, kind, time, version, voiceCode, stage } of valid) {
          const key = device + ':' + eventId;
          if (diagnosticSeen.has(key)) continue;
          logDiagnostic(JSON.stringify({
            source: 'companion-diagnostics', device, kind, time, version,
            ...(kind === 'stage' ? { stage } : {}),
            ...(kind === 'call_error' && voiceDiagnosticCodes.has(voiceCode) ? { voiceCode } : {}),
          }));
          diagnosticSeen.set(key, true);
          if (diagnosticSeen.size > 4000) diagnosticSeen.delete(diagnosticSeen.keys().next().value);
        }
        return ack(true);
      }
      if (frame.type === 'voice-end') {
        if (voiceSession?.id === frame.requestId) await endVoice(voiceSession);
        return;
      }
      if (frame.type === 'voice-activity') {
        if (voiceSession?.timer && voiceSession.id === frame.requestId) keepVoiceActive(voiceSession);
        return;
      }
      if (frame.type === 'voice-start') {
        const { requestId, mode, offer, nickname, familyMessages } = frame;
        if (!messagePattern.test(requestId ?? '')) return;
        const reply = (answer, greeting, error) => send(socket, {
          type: 'voice-answer', requestId, answer, greeting, error,
        });
        if (!voice || !voiceDevices.has(id)) return reply(null, undefined, 'unavailable');
        if (voiceSession) return reply(null, undefined, 'busy');
        if ((mode !== 'question' && mode !== 'help') || typeof offer !== 'string' ||
            !offer.startsWith('v=0') || Buffer.byteLength(offer) > maxVoiceOfferBytes ||
            !/^m=audio /m.test(offer) || /^m=(?!audio |application )/m.test(offer)) {
          return reply(null, undefined, 'invalid_offer');
        }
        const starts = (voiceStarts.get(id) ?? []).filter((time) => now - time < voiceStartWindow);
        if (starts.length >= maxVoiceStarts) {
          return reply(null, undefined, frame.extendedErrors === true ? 'rate_limited' : 'busy');
        }
        starts.push(now);
        voiceStarts.set(id, starts);
        const session = { id: requestId };
        voiceSession = session;
        try {
          const { answer, callId, greeting } = await voice.start(mode, offer, nickname, familyMessages === true);
          session.callId = callId;
          if (voiceSession !== session || online.get(id) !== socket || !reply(answer, greeting)) {
            await endVoice(session);
            return;
          }
          keepVoiceActive(session);
        } catch (error) {
          await endVoice(session);
          if (socket.readyState !== WebSocket.OPEN) return;
          const timeout = error?.name === 'TimeoutError';
          logDiagnostic(JSON.stringify({
            source: 'realtime-voice', kind: timeout ? 'timeout' : 'start_failed',
            ...(error instanceof RealtimeProviderError ? { status: error.status, requestId: error.requestId } : {}),
          }));
          reply(null, undefined, timeout ? 'timeout' : 'provider');
        }
        return;
      }
      if (frame.type === 'turn-request' && messagePattern.test(frame.requestId ?? '')) {
        if (!turn) return send(socket, {
          type: 'turn-credentials', requestId: frame.requestId, iceServers: [],
        });
        try {
          const iceServers = await turn();
          return send(socket, {
            type: 'turn-credentials', requestId: frame.requestId, iceServers,
            expiresAt: Date.now() + 3300000,
          });
        } catch {
          return send(socket, {
            type: 'turn-credentials', requestId: frame.requestId, iceServers: [],
          });
        }
      }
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
  const turnKey = process.env.YORISOI_TURN_KEY_ID;
  const turnSecret = process.env.YORISOI_TURN_SECRET;
  if (Boolean(turnKey) !== Boolean(turnSecret)) throw new Error('set both Cloudflare TURN settings');
  const turn = turnKey && turnSecret ? async () => {
    const endpoint = `https://rtc.live.cloudflare.com/v1/turn/keys/${encodeURIComponent(turnKey)}/credentials/generate-ice-servers`;
    const response = await fetch(endpoint, {
      method: 'POST',
      headers: { Authorization: `Bearer ${turnSecret}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ ttl: 3600 }),
      signal: AbortSignal.timeout(5000),
    });
    if (!response.ok) throw new Error('TURN provider request failed');
    const { iceServers } = await response.json();
    if (!Array.isArray(iceServers) || iceServers.length === 0) throw new Error('missing ICE servers');
    return iceServers;
  } : undefined;
  const voiceKey = process.env.YORISOI_OPENAI_API_KEY;
  const voiceDevices = new Set((process.env.YORISOI_VOICE_DEVICE_IDS ?? '')
    .split(',').map((value) => value.trim()).filter((value) => idPattern.test(value)));
  const voice = voiceKey && voiceDevices.size > 0 ? createRealtimeVoice(voiceKey) : undefined;
  createRelay({ turn, voice, voiceDevices })
    .listen(port, host, () => console.log(`Yorisoi relay on ${host}:${port}`));
}
