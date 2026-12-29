import { createHash, createPublicKey, randomBytes, verify } from 'node:crypto';
import { createServer } from 'node:http';
import { fileURLToPath } from 'node:url';
import { WebSocket, WebSocketServer } from 'ws';
import { createRealtimeVoice, RealtimeProviderError } from './realtime_voice.mjs';
import { createDeviceStatus } from './device_status.mjs';
import { createAssistRelay } from './assist.mjs';
import { searchArea } from './voice_tools.mjs';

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
// Care mode probes journal what they found on the tablet's own screens.
const probeStagePattern = /^wifi_probe_[a-z0-9_]{1,60}$/;
export function diagnosticStage(stage) {
  return typeof stage === 'string' && (diagnosticStages.has(stage) || probeStagePattern.test(stage));
}
const diagnosticStages = new Set([
  'launcher_reload_requested', 'launcher_ready', 'launcher_recovery',
  'standby_started', 'standby_engine_failed', 'standby_stopped',
  'update_check_requested', 'update_check_started', 'update_check_current', 'update_check_found',
  'update_check_failed', 'update_download_started', 'update_download_failed', 'update_apk_rejected',
  'install_submitted', 'install_confirmation_required', 'installer_success', 'installer_failed', 'package_replaced',
  'rescue_download_started', 'rescue_ready', 'rescue_download_failed', 'update_confirmed',
  'anr_download_query', 'anr_work_manager', 'anr_exit_history', 'anr_android_binder', 'anr_flutter', 'anr_unclassified',
  'relay_ready', 'settings_loaded', 'call_invite_received', 'call_media_connected', 'call_ended',
  'call_teardown_started', 'call_teardown_slow', 'call_teardown_failed', 'call_teardown_finished',
  'call_camera_releasing', 'call_camera_released', 'call_end_not_delivered',
  'assist_invite_received', 'assist_wss_ready', 'assist_webrtc_ready', 'assist_first_frame', 'assist_ended',
  'voice_prepare', 'voice_offer_ready', 'voice_answer_received', 'voice_listening', 'voice_disconnected',
  'voice_heard_echo', 'voice_heard_ignore', 'voice_heard_interrupt', 'voice_heard_repeat',
  'voice_overlap_0', 'voice_overlap_20', 'voice_overlap_40', 'voice_overlap_60', 'voice_overlap_80',
  'help_queued', 'help_delivery_confirmed', 'help_queue_failed',
  'help_voice_draft', 'help_voice_confirmed', 'voice_tool_readback_fallback',
  'voiceprint_ready', 'voiceprint_downloading', 'voiceprint_unsupported', 'voiceprint_no_webrtc',
  'voiceprint_no_capture', 'voiceprint_no_render', 'voice_delete_failed',
  'voice_local_hold', 'voice_server_cut', 'voice_commit_failed',
  'voice_heard_backchannel', 'voice_paused_for_listener',
  'voice_pause_cancel_rejected', 'voice_pause_clear_rejected',
  'voiceprint_enrolled', 'voiceprint_removed',
  'voice_mode_help', 'voice_mode_question',
  'voice_speaker_known', 'voice_speaker_unknown', 'voice_speaker_unsure', 'voice_speaker_timeout',
  'wifi_lost_off', 'wifi_lost_disconnected', 'wifi_lost_no_internet', 'wifi_restored', 'wifi_reconnect_ok', 'wifi_reconnect_toggled', 'wifi_reconnect_not_found', 'wifi_reconnect_locked',
  'wifi_probe_page_missing', 'wifi_probe_switch_missing', 'wifi_probe_click_failed',
  'wifi_probe_used_switch', 'wifi_probe_used_row', 'wifi_probe_used_any',
  'daily_restart_requested', 'daily_restart_done', 'daily_restart_skipped_locked', 'daily_restart_not_found', 'daily_restart_menu_missing', 'daily_restart_no_restart',
  'guard_home_unlisted', 'guard_home_other', 'guard_home_late', 'guard_allowed_pip',
  'app_stop_done', 'app_stop_already', 'app_stop_not_found', 'app_stop_no_confirm', 'app_stop_open_failed',
]);
const voiceprintLabels = new Set(['turn', 'echo', 'ignore', 'interrupt', 'repeat', 'backchannel', 'probe', 'identify']);
const voiceprintRoles = new Set(['elder', 'family', 'unknown']);
const voiceprintRoutes = new Set(['speaker', 'earpiece', 'dock', 'usb', 'bluetooth', 'wired', 'other']);

// Speaker similarity scores for one voice turn (voiceprint stage 1): numbers only.
export function voiceprintScores(value) {
  if (!value || typeof value !== 'object' || Array.isArray(value) ||
      !voiceprintLabels.has(value.label)) return null;
  const scores = { label: value.label };
  for (const key of ['render', 'echo', 'user', 'spread', 'enrolled', 'margin', 'session']) {
    const number = value[key];
    if (Number.isSafeInteger(number) && number >= -100 && number <= 100) scores[key] = number;
  }
  if (Number.isSafeInteger(value.speechMs) && value.speechMs >= 0 && value.speechMs <= 60000) {
    scores.speechMs = value.speechMs;
  }
  if (Number.isSafeInteger(value.overlap) && value.overlap >= 0 && value.overlap <= 100) {
    scores.overlap = value.overlap;
  }
  for (const key of ['renderDb', 'captureDb']) {
    const number = value[key];
    if (Number.isSafeInteger(number) && number >= -100 && number <= 0) scores[key] = number;
  }
  if (voiceprintRoutes.has(value.route)) scores.route = value.route;
  if (typeof value.docked === 'boolean') scores.docked = value.docked;
  if (typeof value.paused === 'boolean') scores.paused = value.paused;
  if (typeof value.adapted === 'boolean') scores.adapted = value.adapted;
  if (typeof value.matched === 'boolean') scores.matched = value.matched;
  if (voiceprintRoles.has(value.role)) scores.role = value.role;
  if (value.model === false) scores.model = false;
  return scores;
}
const voiceDiagnosticCodes = new Set([
  'response_conflict', 'response_cancel_not_active', 'rate_limited', 'session_expired',
  'insufficient_quota', 'invalid_request', 'provider_error', 'unknown_error',
]);

const timingStages = {
  voice: ['relay_ready', 'microphone_ready', 'ice_ready', 'answer_received', 'channel_ready', 'listening'],
  video: ['invite_sent', 'accepted', 'media_ready', 'description_sent', 'description_received',
    'local_relay', 'remote_relay', 'connected', 'first_frame'],
  assist: ['invite_sent', 'accepted', 'transport_ready', 'connected', 'first_frame'],
};
const timingOutcomes = new Set([
  'connected', 'ended', 'failed', 'timeout', 'unavailable', 'busy',
  'rateLimited', 'invalidOffer', 'provider', 'disconnected', 'cancelled',
]);

function sessionTiming(frame, role) {
  const { requestId, feature, transport, outcome, version, elapsedMs, stages, path } = frame;
  const known = typeof feature === 'string' && Object.hasOwn(timingStages, feature)
    ? timingStages[feature] : null;
  if (!role || !known || !messagePattern.test(typeof requestId === 'string' ? requestId : '') ||
      (transport !== 'webrtc' && (transport !== 'wss' || feature !== 'assist')) ||
      !timingOutcomes.has(outcome) || typeof version !== 'string' ||
      !/^(?:unknown|[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}\+[0-9]{1,9})$/.test(version) ||
      !Number.isSafeInteger(elapsedMs) || elapsedMs < 0 || elapsedMs > 120000 ||
      !stages || typeof stages !== 'object' || Array.isArray(stages)) return null;
  const measurements = {};
  for (const key of known) {
    if (!Object.hasOwn(stages, key)) continue;
    const value = stages[key];
    if (!Number.isSafeInteger(value) || value < 0 || value > elapsedMs) return null;
    measurements[key] = value;
  }
  // The network route WebRTC chose, e.g. "srflx-relay": local then remote candidate type.
  const route = typeof path === 'string' && /^(?:host|srflx|prflx|relay)-(?:host|srflx|prflx|relay)$/.test(path)
    ? { path } : {};
  return { source: 'session-timing', requestId, role, feature, transport, outcome, version, elapsedMs, stages: measurements, ...route };
}

/**
 * Confirmed delivery between devices that acknowledge events.
 *
 * A socket can look open for a minute after a tablet loses its network, and an
 * event written to it is lost. The recipient therefore acknowledges every event.
 * Unacknowledged events are kept until they expire and sent again when the
 * recipient registers anew; one that stays unacknowledged for a moment makes the
 * relay test the recipient's socket and drop it if it no longer answers, so the
 * device reconnects. Envelopes stay sealed: the relay only holds and resends them.
 */
function createAckedDelivery({ online, ackTimeout, probeTimeout }) {
  const acking = new WeakSet();
  const pending = new Map();
  const probes = new WeakMap();
  const perRecipient = 64;
  const open = (socket) => socket?.readyState === WebSocket.OPEN;
  const tell = (socket, frame) => {
    if (open(socket)) socket.send(JSON.stringify(frame));
  };
  const forget = (to, entry) => {
    clearTimeout(entry.expiry);
    clearTimeout(entry.wait);
    const queue = pending.get(to);
    queue?.delete(entry.event.messageId);
    if (queue?.size === 0) pending.delete(to);
  };
  const probe = (target) => {
    if (!open(target) || probes.has(target)) return;
    probes.set(target, setTimeout(() => {
      probes.delete(target);
      target.terminate();
    }, probeTimeout));
    target.ping();
  };
  const watch = (to, entry, target) => {
    clearTimeout(entry.wait);
    entry.wait = setTimeout(() => {
      if (!entry.pendingSent) {
        entry.pendingSent = true;
        tell(online.get(entry.event.from), { type: 'delivery-pending', messageId: entry.event.messageId });
      }
      if (online.get(to) === target) probe(target);
    }, ackTimeout);
  };
  return {
    registered(socket, id, acks) {
      if (!acks) {
        // An older app cannot confirm, so it would receive these twice.
        for (const entry of pending.get(id)?.values() ?? []) forget(id, entry);
        return;
      }
      acking.add(socket);
      const now = Date.now();
      for (const entry of [...(pending.get(id)?.values() ?? [])]) {
        if (entry.event.expiresAt <= now) {
          forget(id, entry);
        } else if (open(socket) && socket.bufferedAmount <= 65536) {
          socket.send(JSON.stringify(entry.event));
          watch(id, entry, socket);
        }
      }
    },
    relayed(sender, to, event, sent) {
      const target = online.get(to);
      // Keep what an acknowledging recipient got, or what a new app sent to a
      // device that is briefly away; an older sender reports "not online" itself.
      const track = target ? acking.has(target) : acking.has(sender);
      if (!track || (!sent && target && open(target))) return false;
      let queue = pending.get(to);
      if (!queue) pending.set(to, queue = new Map());
      if (queue.size >= perRecipient) forget(to, queue.values().next().value);
      const entry = { event };
      entry.expiry = setTimeout(() => forget(to, entry), Math.max(0, event.expiresAt - Date.now()));
      queue.set(event.messageId, entry);
      if (sent) watch(to, entry, target);
      return !sent;
    },
    acknowledged(socket, id, messageId) {
      if (!acking.has(socket) || typeof messageId !== 'string') return;
      const entry = pending.get(id)?.get(messageId);
      if (!entry) return;
      forget(id, entry);
      tell(online.get(entry.event.from), { type: 'delivered', messageId });
    },
    ponged(socket) {
      clearTimeout(probes.get(socket));
      probes.delete(socket);
    },
  };
}

const updateEvents = new Set([
  'restart_relay_offline', 'rollback_started', 'rollback_failed', 'rollback_unavailable',
]);
const updateReasons = new Set(['relay_not_ready', 'process_not_running']);

/**
 * Reports from the companion's native watchdog, which runs without Flutter and
 * cannot sign: a new version that never reached the relay and was rolled back,
 * or a restart because the relay stayed unreachable. They are only logged.
 */
function createUpdateReports(log) {
  const perAddress = new Map();
  const reply = (response, status) => {
    response.writeHead(status, { 'Content-Type': 'application/json' });
    response.end(JSON.stringify({ ok: status === 200 }));
  };
  return {
    receive(request, response) {
      // Render's proxy is the socket peer; the client is the first forwarded address.
      const forwarded = request.headers['x-forwarded-for'];
      const address = (typeof forwarded === 'string' ? forwarded.split(',')[0].trim() : '') ||
        (request.socket.remoteAddress ?? '');
      const now = Date.now();
      const recent = (perAddress.get(address) ?? []).filter((time) => now - time < 3600000);
      if (recent.length >= 12) return reply(response, 429);
      recent.push(now);
      perAddress.set(address, recent);
      if (perAddress.size > 1000) perAddress.delete(perAddress.keys().next().value);
      const chunks = [];
      let size = 0;
      request.on('data', (chunk) => {
        size += chunk.length;
        if (size > 1024) request.destroy();
        else chunks.push(chunk);
      });
      request.on('end', () => {
        let report;
        try {
          report = JSON.parse(Buffer.concat(chunks).toString('utf8'));
        } catch {
          return reply(response, 400);
        }
        const code = (value) => Number.isSafeInteger(value) && value > 0 && value < 1e9;
        const { device, event, reason, from, to, rescue, version } = report ?? {};
        if (typeof device !== 'string' || !/^[0-9a-f]{16}$/.test(device) ||
            !updateEvents.has(event) || (reason !== undefined && !updateReasons.has(reason)) ||
            !code(to) || (from !== undefined && !code(from)) || (rescue !== undefined && !code(rescue)) ||
            (version !== undefined && (typeof version !== 'string' || !/^[0-9A-Za-z.+-]{1,40}$/.test(version)))) {
          return reply(response, 400);
        }
        log(JSON.stringify({
          source: 'update-watchdog', device, event, to,
          ...(reason ? { reason } : {}), ...(from ? { from } : {}),
          ...(rescue ? { rescue } : {}), ...(version ? { version } : {}),
        }));
        reply(response, 200);
      });
    },
  };
}

export function createRelay({
  turn, voice, voiceDevices = new Set(), logDiagnostic = console.log,
  heartbeatInterval = 30000, sessionTimingEnabled = true,
  ackTimeout = 3000, probeTimeout = 4000,
} = {}) {
  const online = new Map();
  const delivery = createAckedDelivery({ online, ackTimeout, probeTimeout });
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
  const updateReports = createUpdateReports(logDiagnostic);
  const server = createServer((request, response) => {
    if (request.method === 'POST' && request.url === '/update-report') {
      return updateReports.receive(request, response);
    }
    const healthy = request.method === 'GET' && request.url === '/health';
    response.writeHead(healthy ? 200 : 404, { 'Content-Type': 'application/json' });
    response.end(JSON.stringify({
      ok: healthy,
      ...(healthy ? { service: 'yorisoi-relay', protocol: 2, deviceStatus: 1, assistRelay: 1, diagnosticStages: 1, sessionTiming: sessionTimingEnabled ? 1 : 0 } : {}),
    }));
  });
  const sockets = new WebSocketServer({ noServer: true, maxPayload: 32 * 1024 });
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
    let timingCount = 0;
    let timingEnabled = false;
    let lastDiagnostic = 0;
    let voiceSession;
    const endVoice = async (session) => {
      if (voiceSession === session) voiceSession = undefined;
      clearTimeout(session?.timer);
      session?.searchController?.abort();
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
    socket.on('pong', () => {
      awaitingPong.delete(socket);
      delivery.ponged(socket);
    });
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
        timingEnabled = sessionTimingEnabled && frame.sessionTiming === 1;
        const acks = frame.ack === 1;
        send(socket, {
          type: 'ready',
          ...(acks ? { ack: 1 } : {}),
          ...(frame.heartbeat === 1 ? { heartbeat: 1 } : {}),
          ...(frame.diagnostics === 1 ? { diagnostics: 1, diagnosticStages: 1 } : {}),
          ...(statusRole ? { deviceStatus: 1 } : {}),
          ...(frame.assistRelay === 1 ? { assistRelay: 1 } : {}),
          ...(timingEnabled ? { sessionTiming: 1 } : {}),
          ...(voice && voiceDevices.has(id) ? { realtimeVoice: 1, realtimeVoiceActivity: 1,
            ...(typeof voice.search === 'function' ? { voiceTools: 1 } : {}),
          } : {}),
        });
        delivery.registered(socket, id, acks);
        return;
      }
      if (online.get(id) !== socket) return;
      if (frame.type === 'ack') return delivery.acknowledged(socket, id, frame.messageId);

      const now = Date.now();
      if (now - windowStart >= 10000) {
        windowStart = now;
        count = 0;
        statusFrames = 0;
        timingCount = 0;
      }
      if (frame.type === 'device-status-publish' && statusRole === 'companion') {
        if (++statusFrames > 128) return socket.close(1008);
        return deviceStatus.publish(socket, id, frame);
      }
      if (frame.type === 'session-timing' && timingEnabled) {
        if (++timingCount <= 6) {
          const sample = sessionTiming(frame, statusRole);
          if (sample) logDiagnostic(JSON.stringify(sample));
        }
        return;
      }
      // Call setup sends its description and ICE candidates in quick succession.
      if (++count > 60) return socket.close(1008);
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
                (event.kind === 'stage' && diagnosticStage(event.stage)) ||
                (event.kind === 'voiceprint' && voiceprintScores(event.voiceprint))) &&
              Number.isSafeInteger(event.time) && event.time > 0 && event.time <= now + 86400000 &&
              typeof event.version === 'string' &&
              /^(?:unknown|[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}\+[0-9]{1,9})$/.test(event.version));
        if (valid.length === 0) return ack(false);
        lastDiagnostic = now;
        diagnosticCount++;
        const device = createHash('sha256').update(id).digest('hex').slice(0, 16);
        for (const { id: eventId, kind, time, version, voiceCode, stage, voiceprint } of valid) {
          const key = device + ':' + eventId;
          if (diagnosticSeen.has(key)) continue;
          logDiagnostic(JSON.stringify({
            source: 'companion-diagnostics', device, kind, time, version,
            ...(kind === 'stage' ? { stage } : {}),
            ...(kind === 'voiceprint' ? { voiceprint: voiceprintScores(voiceprint) } : {}),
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
      if (frame.type === 'voice-search') {
        const session = voiceSession;
        const { requestId, queryId, query, phone } = frame;
        if (!session?.answered || !session.toolsEnabled || requestId !== session.id ||
            typeof queryId !== 'string' || !messagePattern.test(queryId)) return;
        const reply = (result) => send(socket, { type: 'voice-search-result', requestId, queryId, result });
        const rejected = typeof query !== 'string' || query.trim().length < 2 || query.length > 180 ||
          /\p{C}/u.test(query) ? 'invalid_query' : session.searchController ? 'search_in_progress' :
          session.searchCount >= 12 ? 'search_limit' : undefined;
        if (rejected) {
          logDiagnostic(JSON.stringify({
            source: 'voice-search', kind: phone === true ? 'public_phone' : 'web',
            outcome: 'unavailable', elapsedMs: 0, detail: rejected,
          }));
          return reply({ status: 'unavailable' });
        }
        const controller = new AbortController();
        session.searchController = controller;
        session.searchCount++;
        const started = performance.now();
        let outcome = 'unavailable';
        let providerStatus;
        let detail;
        let providerError;
        try {
          const result = await voice.search(query.trim(), phone === true, controller.signal, session.area);
          const { providerStatus: status, providerError: code, detail: reason, ...publicResult } = result;
          providerStatus = status;
          providerError = typeof code === 'string' && /^[A-Za-z0-9_.:\-]{1,80}$/.test(code) ? code : undefined;
          detail = ['incomplete', 'no_text', 'no_citation', 'network'].includes(reason) ? reason : undefined;
          outcome = ['ok', 'not_found', 'busy', 'unavailable'].includes(result.status)
            ? result.status : 'unavailable';
          if (voiceSession === session) reply(publicResult);
        } catch (error) {
          outcome = error?.name === 'TimeoutError' ? 'timeout' : 'unavailable';
          if (outcome === 'unavailable') detail = 'network';
          if (voiceSession === session) reply({ status: outcome });
        } finally {
          session.searchController = undefined;
          logDiagnostic(JSON.stringify({
            source: 'voice-search', kind: phone === true ? 'public_phone' : 'web',
            outcome, elapsedMs: Math.round(performance.now() - started),
            ...(Number.isInteger(providerStatus) ? { providerStatus } : {}),
            ...(detail ? { detail } : {}),
            ...(providerError ? { providerError } : {}),
          }));
        }
        return;
      }
      if (frame.type === 'voice-start') {
        const { requestId, mode, offer, nickname, familyMessages, localTime, profile, showDetails, speakers } = frame;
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
        const toolsEnabled = typeof voice.search === 'function' && typeof localTime === 'string' &&
          /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,6})?$/.test(localTime);
        const session = { id: requestId, toolsEnabled, searchCount: 0, area: searchArea(profile?.address) };
        voiceSession = session;
        const providerStart = performance.now();
        let providerOutcome = 'failed';
        let providerMs = 0;
        try {
          const { answer, callId, greeting, profileFields, area } = await voice.start(mode, offer, nickname, familyMessages === true, toolsEnabled ? localTime : undefined,
            { profile, details: showDetails === true, speakers: speakers === true });
          providerMs = Math.round(performance.now() - providerStart);
          providerOutcome = 'connected';
          session.callId = callId;
          // Only whether a profile arrived, never its content.
          logDiagnostic(JSON.stringify({
            source: 'realtime-voice', kind: 'profile',
            profileFields: Number.isInteger(profileFields) ? profileFields : 0, area: area === true,
          }));
          if (voiceSession !== session || online.get(id) !== socket || !reply(answer, greeting)) {
            await endVoice(session);
            return;
          }
          session.answered = true;
          keepVoiceActive(session);
        } catch (error) {
          providerMs = Math.round(performance.now() - providerStart);
          await endVoice(session);
          if (socket.readyState !== WebSocket.OPEN) return;
          const timeout = error?.name === 'TimeoutError';
          logDiagnostic(JSON.stringify({
            source: 'realtime-voice', kind: timeout ? 'timeout' : 'start_failed',
            ...(error instanceof RealtimeProviderError ? { status: error.status, requestId: error.requestId } : {}),
          }));
          if (timeout) providerOutcome = 'timeout';
          reply(null, undefined, timeout ? 'timeout' : 'provider');
        } finally {
          if (timingEnabled) logDiagnostic(JSON.stringify({
            source: 'session-timing-provider', requestId, feature: 'voice', transport: 'webrtc',
            outcome: providerOutcome, elapsedMs: providerMs,
          }));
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
          typeof envelope !== 'string' || !/^[A-Za-z0-9_-]{1,16384}$/.test(envelope)) {
        return socket.close(1008);
      }
      const event = { type: 'event', from: id, messageId, expiresAt, envelope };
      const sent = send(online.get(to), event);
      const queued = delivery.relayed(socket, to, event, sent);
      send(socket, { type: 'delivery', messageId, sent, ...(queued ? { queued: true } : {}) });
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
  const list = (value) => (value ?? '').split(',').map((item) => item.trim())
    .filter((item) => /^[A-Za-z0-9._-]{1,80}$/.test(item));
  const realtimeModel = list(process.env.YORISOI_REALTIME_MODEL)[0];
  const searchModels = list(process.env.YORISOI_SEARCH_MODELS);
  const voice = voiceKey && voiceDevices.size > 0 ? createRealtimeVoice(voiceKey, {
    ...(realtimeModel ? { model: realtimeModel } : {}),
    ...(searchModels.length ? { searchModels } : {}),
  }) : undefined;
  createRelay({ turn, voice, voiceDevices, sessionTimingEnabled: process.env.YORISOI_SESSION_TIMING !== '0' })
    .listen(port, host, () => console.log(`Yorisoi relay on ${host}:${port}`));
}
