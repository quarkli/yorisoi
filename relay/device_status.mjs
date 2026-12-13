const deviceId = /^[A-Za-z0-9_-]{43}$/;
const batchId = /^[A-Za-z0-9_-]{22}$/;
const sealedStatus = /^[A-Za-z0-9_-]{1,2048}$/;
const freshness = 35000;

export function createDeviceStatus(online, send) {
  const publishers = new WeakMap();
  const subscriptions = new WeakMap();
  const watchers = new Map();

  function notify(socket, watcher, companion) {
    const target = online.get(companion);
    const publisher = publishers.get(target);
    const sample = publisher?.sample;
    const authorized = sample?.members.has(watcher.family);
    const envelope = sample?.members.get(watcher.family);
    const remaining = sample ? sample.expiresAt - Date.now() : 0;
    const state = target && !publisher ? 'legacy' : authorized ? 'online' : 'offline';
    const batch = envelope && remaining > 0 ? sample.batch : undefined;
    if (watcher.state === state && watcher.batch === batch) return;
    if (send(socket, {
      type: 'device-status', companion, state,
      ...(batch ? { batch, envelope, validFor: remaining } : {}),
    })) Object.assign(watcher, { state, batch });
  }

  function changed(companion) {
    for (const [socket, watcher] of watchers.get(companion) ?? []) {
      notify(socket, watcher, companion);
    }
  }

  function unsubscribe(socket) {
    const old = subscriptions.get(socket);
    if (!old) return;
    const group = watchers.get(old);
    group.delete(socket);
    if (group.size === 0) watchers.delete(old);
    subscriptions.delete(socket);
  }

  return {
    registered(socket, id, role) {
      if (role === 'companion') publishers.set(socket, {});
      changed(id);
    },
    disconnected(socket, id) {
      unsubscribe(socket);
      clearTimeout(publishers.get(socket)?.expiry);
      if (!online.has(id)) changed(id);
    },
    refresh(socket) {
      const companion = subscriptions.get(socket);
      if (companion) notify(socket, watchers.get(companion).get(socket), companion);
    },
    watch(socket, id, companion) {
      if (typeof companion !== 'string' || !deviceId.test(companion) || companion === id) return;
      unsubscribe(socket);
      const group = watchers.get(companion) ?? new Map();
      const watcher = { family: id };
      group.set(socket, watcher);
      watchers.set(companion, group);
      subscriptions.set(socket, companion);
      notify(socket, watcher, companion);
    },
    publish(socket, id, { batch, members, first, last }) {
      const publisher = publishers.get(socket);
      if (!publisher || typeof batch !== 'string' || !batchId.test(batch) ||
          !Array.isArray(members) || members.length > 8 ||
          !members.every((item) => Array.isArray(item) && item.length === 2 &&
            typeof item[0] === 'string' && deviceId.test(item[0]) && item[0] !== id &&
            (item[1] === null || (typeof item[1] === 'string' && sealedStatus.test(item[1]))))) return;
      if (first === true) publisher.draft = { batch, members: new Map() };
      const draft = publisher.draft;
      if (draft?.batch !== batch) return;
      if (draft.members.size + members.length > 512) {
        publisher.draft = undefined;
        return;
      }
      for (const [family, envelope] of members) draft.members.set(family, envelope);
      if (last !== true) return;
      const sample = { ...draft, expiresAt: Date.now() + freshness };
      publisher.sample = sample;
      publisher.draft = undefined;
      clearTimeout(publisher.expiry);
      publisher.expiry = setTimeout(() => {
        for (const family of sample.members.keys()) sample.members.set(family, null);
        if (online.get(id) === socket) changed(id);
      }, freshness);
      publisher.expiry.unref();
      changed(id);
    },
  };
}
