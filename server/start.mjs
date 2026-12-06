import { createMailboxServer } from './mailbox.mjs';

const {
  YORISOI_SETUP_TOKEN: setupToken,
  YORISOI_DATABASE: databasePath = './mailbox.sqlite',
  YORISOI_HOST: host = '127.0.0.1',
  YORISOI_PORT: port = '8080',
  YORISOI_FIREBASE_PROJECT: projectId,
  YORISOI_TURN_KEY_ID: turnKey,
  YORISOI_TURN_SECRET: turnSecret,
} = process.env;

let wake;
if (projectId) {
  const { initializeApp } = await import('firebase-admin/app');
  const { getMessaging } = await import('firebase-admin/messaging');
  const messaging = getMessaging(initializeApp({ projectId }));
  wake = async (token, messageId, expiresAt) => {
    const ttl = expiresAt - Date.now();
    if (ttl <= 0) throw new Error('expired');
    return messaging.send({
      token,
      data: { type: 'mailbox', messageId },
      android: { priority: 'high', ttl },
    });
  };
}

if (Boolean(turnKey) !== Boolean(turnSecret)) throw new Error('set both Cloudflare TURN settings');
let turn;
if (turnKey && turnSecret) {
  turn = async () => {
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
    return { iceServers };
  };
}

const server = createMailboxServer({ databasePath, setupToken, wake, turn });
server.listen(Number(port), host, () => {
  console.log(`Yorisoi mailbox listening on ${host}:${port}`);
});
