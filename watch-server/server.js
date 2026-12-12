import http from 'node:http';
import { randomBytes, randomUUID, timingSafeEqual } from 'node:crypto';
import { performance } from 'node:perf_hooks';
import { WebSocket, WebSocketServer } from 'ws';

const ALPHABET = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
const MAX_PAYLOAD = 16 * 1024;
// Leave room for both bounded peer names and the welcome/state envelope on outbound frames.
const MAX_DESCRIPTOR_BYTES = MAX_PAYLOAD - 2 * 1024;
const ERRORS = {
  bad_message: 'Invalid message.', not_found: 'Room or reservation not found.',
  full: 'Room is full.', forbidden: 'Action not permitted.', stale: 'State changed; use the latest snapshot.',
  not_ready: 'Both participants must be ready.', rate_limited: 'Message rate exceeded.',
  capacity: 'Server capacity reached.', mismatch: 'Media durations do not match.',
};
const object = value => value !== null && typeof value === 'object' && !Array.isArray(value);
const number = value => typeof value === 'number' && Number.isFinite(value);
const integer = value => Number.isSafeInteger(value) && value >= 0;
const text = (value, max) => typeof value === 'string' && value.trim().length > 0 && value.length <= max && !/[\u0000-\u001f\u007f]/u.test(value);
const duration = value => number(value) && value > 0 && value <= 604800;
const exact = (value, keys) => object(value) && Object.keys(value).every(key => keys.includes(key));

export function normalizeCode(code) {
  if (typeof code !== 'string' || !/^(?:[0-9A-HJKMNP-TV-Z]{12}|[0-9A-HJKMNP-TV-Z]{4}-[0-9A-HJKMNP-TV-Z]{4}-[0-9A-HJKMNP-TV-Z]{4})$/iu.test(code)) return null;
  return code.replaceAll('-', '').toUpperCase();
}

function streamURL(value, max = 4096) {
  if (typeof value !== 'string' || value.length > max || /[\s\\#]/u.test(value)) return false;
  try { const u = new URL(value); return ['http:', 'https:'].includes(u.protocol) && !!u.hostname && !u.username && !u.password; } catch { return false; }
}
export function validateStream(value) {
  return exact(value, ['url', 'referer', 'duration', 'subtitles']) && streamURL(value.url)
    && (value.referer === undefined || streamURL(value.referer, 2048))
    && (value.duration === undefined || duration(value.duration))
    && (value.subtitles === undefined || Array.isArray(value.subtitles) && value.subtitles.length <= 8
      && value.subtitles.every(s => exact(s, ['label', 'url']) && text(s.label, 160) && streamURL(s.url)));
}
export function validateDescriptor(value) {
  if (!object(value) || !text(value.title, 300)) return false;
  if (value.kind === 'local') {
    return exact(value, ['kind', 'title', 'duration', 'fingerprint']) && duration(value.duration)
      && typeof value.fingerprint === 'string' && /^[0-9a-f]{64}$/u.test(value.fingerprint);
  }
  if (value.kind !== 'catalog' || !exact(value, ['kind', 'pageURL', 'title', 'year', 'folderTitles', 'voiceTitle', 'qualityHeight', 'stream'])) return false;
  if (value.stream !== undefined && !validateStream(value.stream)) return false;
  if (typeof value.pageURL !== 'string' || value.pageURL.length > 2048 || /[\s\\]/u.test(value.pageURL)) return false;
  try {
    const url = new URL(value.pageURL);
    const path = decodeURIComponent(url.pathname);
    if (!['http:', 'https:'].includes(url.protocol) || !url.hostname || url.username || url.password || url.search || url.hash
      || value.pageURL.includes('?') || value.pageURL.includes('#')
      || /\.(?:m3u8|mp4|webm|mkv|mpd)(?:\/|$)/iu.test(path) || /(?:^|\/)embed(?:\/|$)/iu.test(path)) return false;
  } catch { return false; }
  // The shared v1 fixture uses a string year; native clients may omit unknown metadata.
  return (value.year === undefined || value.year === '' || text(value.year, 100)
      || (Number.isInteger(value.year) && value.year >= 0 && value.year <= 9999))
    && Array.isArray(value.folderTitles) && value.folderTitles.length <= 16 && value.folderTitles.every(item => text(item, 160))
    && (value.voiceTitle === undefined || value.voiceTitle === '' || text(value.voiceTitle, 160))
    && Number.isInteger(value.qualityHeight) && value.qualityHeight >= 0 && value.qualityHeight <= 8640
    && Buffer.byteLength(JSON.stringify(value)) <= MAX_DESCRIPTOR_BYTES;
}

function validMessage(message) {
  if (!object(message) || message.v !== 1 || typeof message.type !== 'string') return false;
  const keys = (...fields) => exact(message, ['v', 'type', ...fields]);
  switch (message.type) {
    case 'create': return keys('name') && text(message.name, 80);
    case 'join': return keys('code', 'name') && normalizeCode(message.code) !== null && text(message.name, 80);
    case 'resume': return keys('code', 'participantId', 'resumeToken') && normalizeCode(message.code) !== null
      && typeof message.participantId === 'string' && /^[0-9a-f-]{36}$/u.test(message.participantId)
      && typeof message.resumeToken === 'string' && /^[A-Za-z0-9_-]{43}$/u.test(message.resumeToken);
    case 'ping': return keys('t0') && number(message.t0) && message.t0 >= 0;
    // v2: a null descriptor removes the media from the room ("watch alone").
    case 'media': return keys('descriptor', 'position') && (message.descriptor === null || validateDescriptor(message.descriptor))
      && (message.position === undefined || number(message.position) && message.position >= 0 && message.position <= 604800);
    case 'ready': return keys('epoch', 'barrier', 'ready', 'buffering', 'duration') && integer(message.epoch) && integer(message.barrier)
      && typeof message.ready === 'boolean' && typeof message.buffering === 'boolean'
      && (message.duration === undefined || duration(message.duration));
    case 'control': return keys('epoch', 'revision', 'action', 'position', 'rate') && integer(message.epoch) && integer(message.revision)
      && ['play', 'pause', 'seek', 'rate'].includes(message.action)
      && (message.action === 'seek' ? number(message.position) && message.position >= 0 : message.position === undefined)
      && (message.action === 'rate' ? number(message.rate) && message.rate >= 0.5 && message.rate <= 2 : message.rate === undefined);
    case 'viewing': return keys('epoch', 'viewing') && integer(message.epoch) && typeof message.viewing === 'boolean';
    case 'leave': case 'close': return keys();
    default: return false;
  }
}

export function startDelay(rtts, upper = 400) {
  if (!rtts.length || rtts.some(rtt => !Number.isFinite(rtt) || rtt < 0)) return Math.min(upper, 400);
  return Math.min(upper, Math.max(250, Math.min(400, Math.max(...rtts) + 150)));
}
export function recordRTT(samples, value) {
  samples.push(Math.max(0, value));
  if (samples.length > 4) samples.shift();
  return Math.min(...samples);
}

function positive(value, fallback, label, allowZero = false) {
  const result = value ?? fallback;
  if (!number(result) || (allowZero ? result < 0 : result <= 0)) throw new TypeError(`Invalid ${label}`);
  return result;
}

/** One process, in-memory rooms. Construction never opens a listener. */
export function createWatchServer(options = {}) {
  const host = options.host ?? '127.0.0.1';
  const port = options.port ?? 0;
  if (!Number.isInteger(port) || port < 0 || port > 65535) throw new TypeError('Invalid port');
  const config = {
    maxRooms: positive(options.maxRooms, 100, 'maxRooms'),
    maxConnections: positive(options.maxConnections, 400, 'maxConnections'),
    maxConnectionsPerIP: positive(options.maxConnectionsPerIP, 400, 'maxConnectionsPerIP'),
    messagesPerSecond: positive(options.messagesPerSecond, 10, 'messagesPerSecond'),
    messageBurst: positive(options.messageBurst, 20, 'messageBurst'),
    authTimeoutMs: positive(options.authTimeoutMs, 10000, 'authTimeoutMs'),
    maxBufferedAmount: positive(options.maxBufferedAmount, 65536, 'maxBufferedAmount'),
    reservationMs: positive(options.reservationMs, 60000, 'reservationMs'),
    maxAgeMs: positive(options.maxAgeMs, 12 * 60 * 60 * 1000, 'maxAgeMs'),
    heartbeatMs: positive(options.heartbeatMs, 15000, 'heartbeatMs'),
    maintenanceMs: positive(options.maintenanceMs, 250, 'maintenanceMs'),
    playingSnapshotMs: positive(options.playingSnapshotMs, 1000, 'playingSnapshotMs'),
    pausedSnapshotMs: positive(options.pausedSnapshotMs, 5000, 'pausedSnapshotMs'),
    startDelayMs: positive(options.startDelayMs, 400, 'startDelayMs', true),
    maxPeers: positive(options.maxPeers, 8, 'maxPeers'),
    // A play sent before its sender saw a peer's pause cancels that pause within this window.
    pauseUndoMs: positive(options.pauseUndoMs, 3000, 'pauseUndoMs'),
    shutdownTimeoutMs: positive(options.shutdownTimeoutMs, 1000, 'shutdownTimeoutMs'),
  };
  const allowedOrigins = new Set(options.allowedOrigins ?? []);
  const originWall = Date.now();
  const originMono = performance.now();
  const now = () => originWall + performance.now() - originMono;
  const rooms = new Map();
  const connections = new Map();
  const ipCounts = new Map();
  const counters = { connections_total: 0, messages_total: 0, errors_total: 0, rate_limited_total: 0, backpressure_total: 0, rejected_total: 0, rooms_created_total: 0 };
  let closing = false;
  let closePromise;
  let listenPromise;
  let maintenance;
  let heartbeat;

  function getMetrics() {
    return { ...counters, rooms: rooms.size, connections: connections.size,
      reservations: [...rooms.values()].reduce((sum, room) => sum + room.peers.length, 0),
      rss_bytes: process.memoryUsage().rss, uptime_seconds: (now() - originWall) / 1000 };
  }
  const server = http.createServer((request, response) => {
    response.setHeader('Cache-Control', 'no-store');
    response.setHeader('X-Content-Type-Options', 'nosniff');
    if (request.method !== 'GET') { response.writeHead(405, { Allow: 'GET' }); response.end(); return; }
    if (request.url === '/healthz') {
      response.writeHead(closing ? 503 : 200, { 'Content-Type': 'application/json' });
      response.end(JSON.stringify({ ok: !closing }));
    } else if (request.url === '/metrics') {
      response.writeHead(200, { 'Content-Type': 'text/plain; version=0.0.4; charset=utf-8' });
      response.end(Object.entries(getMetrics()).map(([key, value]) => `watch_${key} ${value}\n`).join(''));
    } else { response.writeHead(404); response.end(); }
  });
  server.requestTimeout = 10000;
  server.headersTimeout = 10000;
  server.keepAliveTimeout = 5000;
  const wss = new WebSocketServer({ noServer: true, maxPayload: MAX_PAYLOAD, perMessageDeflate: false });

  function closeSocket(socket, code = 1000, reason = 'Closed') {
    if (socket.readyState === WebSocket.OPEN) socket.close(code, reason);
    const connection = connections.get(socket);
    if (connection && !connection.closeTimer) {
      connection.closeTimer = setTimeout(() => socket.terminate(), config.shutdownTimeoutMs);
      connection.closeTimer.unref();
    }
  }
  function send(socket, value) {
    if (socket.readyState !== WebSocket.OPEN) return false;
    const payload = JSON.stringify({ v: 1, ...value });
    if (socket.bufferedAmount + Buffer.byteLength(payload) > config.maxBufferedAmount) {
      counters.backpressure_total++;
      closeSocket(socket, 1013, 'Slow consumer');
      return false;
    }
    socket.send(payload, error => { if (error) socket.terminate(); });
    return true;
  }
  function error(socket, code) {
    counters.errors_total++;
    send(socket, { type: 'error', code, message: ERRORS[code] });
  }
  function snapshot(room, type = 'snapshot', peer = null) {
    const result = { type, code: room.code, serverTime: now(), epoch: room.epoch, barrier: room.barrier,
      media: room.media, mediaBy: room.mediaBy, state: { ...room.state }, lastControl: room.lastControl ?? null, peers: room.peers.map(item => ({
        id: item.id, name: item.name, isHost: item.isHost, connected: item.socket !== null,
        ready: item.ready, buffering: item.buffering, catchingUp: !!item.catchingUp, viewing: item.viewing, ...(item.duration === undefined ? {} : { duration: item.duration }),
      })) };
    if (peer) Object.assign(result, { participantId: peer.id, resumeToken: peer.token, isHost: peer.isHost });
    return result;
  }
  function broadcast(room) {
    room.lastSnapshot = now();
    const value = snapshot(room);
    for (const peer of room.peers) if (peer.socket) send(peer.socket, value);
  }
  function commonDuration(room) {
    const values = room.peers.map(peer => peer.duration).filter(duration);
    if (room.media?.kind === 'local') values.push(room.media.duration);
    return values.length ? Math.min(...values) : Infinity;
  }
  function positionAt(room, time = now()) {
    return Math.min(commonDuration(room), room.state.position + (room.state.paused ? 0 : Math.max(0, time - room.state.at) / 1000 * room.state.rate));
  }
  function update(room, fields) {
    room.state = { ...room.state, position: positionAt(room), at: now(), ...fields, revision: room.state.revision + 1 };
  }
  function barrier(room) {
    room.barrier++;
    for (const peer of room.peers) peer.ready = false;
  }
  // Everyone the room waits for is ready: connected viewers that are not catching up (joining,
  // rejoining or dropped out of playback — they catch up to the running timeline on their own).
  function allReady(room) {
    const needed = room.peers.filter(peer => peer.socket?.readyState === WebSocket.OPEN && !peer.catchingUp);
    return room.media !== null && needed.length > 0 && needed.every(peer => peer.ready && !peer.buffering)
      && !durationsMismatch(room);
  }
  function durationsMismatch(room) {
    if (room.media?.kind === 'local') {
      return room.peers.some(peer => !duration(peer.duration) || Math.abs(peer.duration - room.media.duration) > 0.5);
    }
    const values = room.peers.map(peer => peer.duration).filter(duration);
    return values.length > 1 && Math.max(...values) - Math.min(...values) > 2;
  }
  function roomDelay(room) {
    return startDelay(room.peers.filter(peer => peer.socket?.readyState === WebSocket.OPEN && !peer.catchingUp)
      .map(peer => connections.get(peer.socket)?.rtt ?? null), config.startDelayMs);
  }
  function ping(connection) {
    if (connection.socket.readyState !== WebSocket.OPEN) return;
    connection.pingAt = now();
    connection.alive = false;
    connection.socket.ping(String(connection.pingAt));
  }
  function continueIfReady(room) {
    if (room.state.paused && room.desiredPlaying && allReady(room)) update(room, { paused: false, at: now() + roomDelay(room), reason: 'play' });
  }
  function setMedia(room, descriptor, by, position = 0) {
    room.media = descriptor;
    room.mediaBy = by;
    room.epoch++;
    barrier(room);
    room.desiredPlaying = false;
    room.pauseUndo = null;
    // A new video waits for everyone; only its sender has it open so far.
    for (const item of room.peers) {
      item.buffering = false; item.duration = undefined; item.catchingUp = false;
      item.viewing = descriptor !== null && item.id === by;
    }
    update(room, { paused: true, position, rate: 1, reason: 'media' });
  }
  // The last viewer closed the video: there is nobody to join, so it leaves the room. A dropped
  // viewer still counts until their reservation expires.
  function clearIfAbandoned(room) {
    if (!room.media || room.peers.some(peer => peer.viewing)) return false;
    setMedia(room, null, null);
    return true;
  }
  function closeRoom(room, reason) {
    if (!rooms.delete(room.key)) return;
    for (const peer of room.peers) {
      if (!peer.socket) continue;
      const socket = peer.socket;
      const connection = connections.get(socket);
      if (connection) { connection.room = null; connection.peer = null; }
      send(socket, { type: 'closed', reason });
      closeSocket(socket);
      peer.socket = null;
    }
    room.peers.length = 0;
  }
  function expireRoom(room, time) {
    if (time - room.createdAt >= config.maxAgeMs) { closeRoom(room, 'expired'); return true; }
    if (room.peers.some(peer => peer.isHost && !peer.socket && time >= peer.expiresAt)) {
      closeRoom(room, 'host_timeout'); return true;
    }
    const survivors = room.peers.filter(peer => peer.socket || time < peer.expiresAt);
    if (survivors.length !== room.peers.length) { room.peers = survivors; clearIfAbandoned(room); broadcast(room); }
    if (!room.peers.length) { closeRoom(room, 'empty'); return true; }
    return false;
  }
  function attach(connection, room, peer) {
    connection.room = room;
    connection.peer = peer;
    peer.socket = connection.socket;
    peer.expiresAt = Infinity;
    clearTimeout(connection.authTimer);
    peer.ready = false; peer.buffering = false;
    // (Re)joining never stops the others: the newcomer loads, catches up and joins in.
    if (room.media) peer.catchingUp = true;
    else { barrier(room); update(room, { paused: true, reason: 'empty' }); }
    send(connection.socket, snapshot(room, 'welcome', peer));
    broadcast(room);
    ping(connection);
  }
  function makePeer(name, isHost) {
    return { id: randomUUID(), token: randomBytes(32).toString('base64url'), name: name.trim(), isHost,
      socket: null, ready: false, buffering: false, viewing: false, duration: undefined, expiresAt: Infinity };
  }
  function authenticate(connection, message) {
    if (connection.room) { error(connection.socket, 'forbidden'); return; }
    if (message.type === 'create') {
      for (const room of rooms.values()) expireRoom(room, now());
      if (rooms.size >= config.maxRooms) { error(connection.socket, 'capacity'); return; }
      let key;
      do { key = [...randomBytes(12)].map(value => ALPHABET[value & 31]).join(''); } while (rooms.has(key));
      const room = { key, code: key.match(/.{4}/gu).join('-'), epoch: 0, barrier: 0, media: null, mediaBy: null, peers: [],
        desiredPlaying: false, createdAt: now(), lastSnapshot: now(),
        state: { revision: 0, paused: true, position: 0, rate: 1, at: now(), reason: 'empty' } };
      const peer = makePeer(message.name, true);
      room.peers.push(peer);
      rooms.set(key, room);
      counters.rooms_created_total++;
      attach(connection, room, peer);
      return;
    }
    const room = rooms.get(normalizeCode(message.code));
    if (!room || expireRoom(room, now())) { error(connection.socket, 'not_found'); return; }
    if (message.type === 'join') {
      // A returning viewer (same name, disconnected) replaces their own old reservation.
      room.peers = room.peers.filter(item => item.isHost || item.socket || item.name !== message.name.trim());
      if (room.peers.length >= config.maxPeers) {
        // v2: a returning guest with the right code replaces its own disconnected reservation
        // (the old participantId/resumeToken become invalid). A connected guest still means full.
        const stale = room.peers.find(item => !item.isHost && !item.socket);
        if (!stale) { error(connection.socket, 'full'); return; }
        room.peers = room.peers.filter(item => item !== stale);
      }
      const peer = makePeer(message.name, false);
      room.peers.push(peer);
      attach(connection, room, peer);
    } else {
      const peer = room.peers.find(item => item.id === message.participantId);
      if (!peer || !timingSafeEqual(Buffer.from(peer.token), Buffer.from(message.resumeToken)) || peer.socket) {
        error(connection.socket, 'forbidden'); return;
      }
      peer.buffering = false;
      attach(connection, room, peer);
    }
  }
  function ready(connection, message) {
    const { room, peer, socket } = connection;
    if (message.epoch !== room.epoch || message.barrier !== room.barrier) {
      send(socket, snapshot(room)); error(socket, 'stale'); return;
    }
    if (!room.media) { error(socket, 'not_ready'); return; }
    // A newly reported stall invalidates every in-flight readiness acknowledgement. Only a viewer
    // the room waits for can stall it; a catching-up viewer just keeps loading.
    const reportsReady = message.ready && !message.buffering;
    if (message.buffering && !peer.catchingUp && !room.peers.some(item => item.buffering && !item.catchingUp)) {
      barrier(room);
      room.desiredPlaying ||= !room.state.paused;
      update(room, { paused: true, reason: 'buffering' });
    }
    // A viewer who was ready and drops out catches up instead of stopping everyone.
    if (peer.ready && !reportsReady && !message.buffering) peer.catchingUp = true;
    if (reportsReady) peer.catchingUp = false;
    if (reportsReady || message.buffering) peer.viewing = true; // Clients before 2.9.2 never send `viewing`.
    peer.buffering = message.buffering;
    // Omission means "no new measurement", not permission to forget a known mismatch.
    if (message.duration !== undefined) peer.duration = message.duration;
    peer.ready = message.ready && !message.buffering;
    const mismatch = peer.ready && (room.media.kind === 'local'
      ? !duration(peer.duration) || Math.abs(peer.duration - room.media.duration) > 0.5
      : duration(peer.duration) && room.peers.some(other => other !== peer && duration(other.duration) && Math.abs(peer.duration - other.duration) > 2));
    if (mismatch) { peer.ready = false; error(socket, 'mismatch'); }
    if (!allReady(room) && !room.state.paused) {
      room.desiredPlaying = true;
      update(room, { paused: true, reason: peer.buffering ? 'buffering' : 'waiting' });
    } else if (room.state.paused) {
      continueIfReady(room);
    }
    broadcast(room);
  }
  // The video is open on this device (true) or its window was closed (false).
  function viewing(connection, message) {
    const { room, peer } = connection;
    if (!room.media || message.epoch !== room.epoch || peer.viewing === message.viewing) return;
    peer.viewing = message.viewing;
    if (!peer.viewing) {
      // The others do not wait for someone who closed it; reopening catches up.
      peer.ready = false; peer.buffering = false; peer.catchingUp = true;
      if (!clearIfAbandoned(room)) continueIfReady(room);
    }
    broadcast(room);
  }
  function control(connection, message) {
    const { room, socket, peer } = connection;
    if (message.epoch !== room.epoch) {
      send(socket, snapshot(room)); error(socket, 'stale'); return;
    }
    if (!room.media) { error(socket, 'not_ready'); return; }
    // `revision` is the last state the sender had seen. Controls are last-writer-wins; every
    // snapshot echoes the last control so its sender can skip intermediate states.
    const seen = message.revision;
    room.lastControl = { by: peer.id, action: message.action, revision: seen };
    switch (message.action) {
      case 'pause':
        if (!room.state.paused) room.pauseUndo = { revision: room.state.revision + 1, by: peer.id, running: { ...room.state }, at: now() };
        if (room.state.paused && !room.desiredPlaying) break;
        room.desiredPlaying = false;
        update(room, { paused: true, reason: 'pause' });
        break;
      case 'play': {
        const undo = room.pauseUndo;
        if (undo && undo.revision === room.state.revision && seen < undo.revision && undo.by !== peer.id
          && now() - undo.at <= config.pauseUndoMs && allReady(room)) {
          // Pause and play crossed on the wire: the play wins and the pause never happened.
          room.desiredPlaying = true;
          const running = undo.running;
          const position = Math.min(commonDuration(room), running.position + Math.max(0, now() - running.at) / 1000 * running.rate);
          update(room, { paused: false, position, rate: running.rate, at: now(), reason: 'play' });
        } else if (!room.state.paused) {
          room.desiredPlaying = true;
        } else if (!allReady(room)) {
          room.desiredPlaying = true;
          if (room.state.reason !== 'waiting') update(room, { paused: true, reason: 'waiting' });
        } else {
          room.desiredPlaying = true;
          update(room, { paused: false, at: now() + roomDelay(room), reason: 'play' });
        }
        break;
      }
      case 'seek':
        if (message.position > commonDuration(room)) { error(socket, 'bad_message'); return; }
        room.desiredPlaying ||= !room.state.paused;
        barrier(room);
        update(room, { paused: true, position: message.position, reason: 'seek' });
        break;
      case 'rate':
        update(room, { rate: message.rate, at: now() + (room.state.paused ? 0 : roomDelay(room)), reason: 'rate' });
        break;
    }
    // Always broadcast, even without a state change: it carries the sender's acknowledgement.
    broadcast(room);
  }
  function receive(connection, data, isBinary) {
    if (closing || connection.socket.readyState !== WebSocket.OPEN) return;
    counters.messages_total++;
    const time = now();
    connection.tokens = Math.min(config.messageBurst, connection.tokens + (time - connection.lastMessage) / 1000 * config.messagesPerSecond);
    connection.lastMessage = time;
    if (connection.tokens < 1) {
      counters.rate_limited_total++;
      error(connection.socket, 'rate_limited');
      closeSocket(connection.socket, 1008, 'Rate limited');
      return;
    }
    connection.tokens--;
    let message;
    try { if (isBinary) throw new Error(); message = JSON.parse(data.toString('utf8')); } catch { error(connection.socket, 'bad_message'); return; }
    if (!validMessage(message)) { error(connection.socket, 'bad_message'); return; }
    if (message.type === 'ping') { send(connection.socket, { type: 'pong', t0: message.t0, serverTime: now() }); return; }
    if (['create', 'join', 'resume'].includes(message.type)) { authenticate(connection, message); return; }
    const { room, peer, socket } = connection;
    if (!room) { error(socket, 'forbidden'); return; }
    if (expireRoom(room, time)) return;
    switch (message.type) {
      case 'media':
        // The sender shares where it is (or its bookmark), so the room does not restart from 00:00.
        setMedia(room, message.descriptor, peer.id, message.descriptor
          ? Math.min(message.position ?? 0, message.descriptor.kind === 'local' ? message.descriptor.duration : Infinity) : 0);
        broadcast(room);
        break;
      case 'ready': ready(connection, message); break;
      case 'viewing': viewing(connection, message); break;
      case 'control': control(connection, message); break;
      case 'close':
        if (peer.isHost) closeRoom(room, 'host_closed'); else error(socket, 'forbidden');
        break;
      case 'leave':
        if (peer.isHost) { closeRoom(room, 'host_left'); return; }
        connection.room = null; connection.peer = null; peer.socket = null;
        room.peers = room.peers.filter(item => item !== peer);
        if (!clearIfAbandoned(room)) continueIfReady(room);
        send(socket, { type: 'closed', reason: 'left' });
        closeSocket(socket);
        broadcast(room);
        break;
    }
  }
  server.on('upgrade', (request, socket, head) => {
    const ip = request.socket.remoteAddress ?? 'unknown'; // Never trust forwarded headers.
    let status;
    if (request.url !== '/ws') status = 404;
    else if (request.headers.origin !== undefined && !allowedOrigins.has(request.headers.origin)) status = 403;
    else if (closing || connections.size >= config.maxConnections || (ipCounts.get(ip) ?? 0) >= config.maxConnectionsPerIP) status = 503;
    if (status) {
      counters.rejected_total++;
      socket.end(`HTTP/1.1 ${status} Rejected\r\nConnection: close\r\nContent-Length: 0\r\n\r\n`);
      return;
    }
    wss.handleUpgrade(request, socket, head, ws => wss.emit('connection', ws, ip));
  });
  wss.on('connection', (socket, ip) => {
    // Explicit as well as ws's setSocket default: tiny state/pong frames must not wait for ACKs.
    socket._socket?.setNoDelay?.(true);
    counters.connections_total++;
    ipCounts.set(ip, (ipCounts.get(ip) ?? 0) + 1);
    const connection = { socket, ip, room: null, peer: null, tokens: config.messageBurst, lastMessage: now(), alive: true, closeTimer: null };
    connections.set(socket, connection);
    connection.authTimer = setTimeout(() => closeSocket(socket, 1008, 'Authentication timeout'), config.authTimeoutMs);
    connection.authTimer.unref();
    connection.rttSamples = [];
    socket.on('pong', data => {
      connection.alive = true;
      if (connection.pingAt !== undefined && data.toString() === String(connection.pingAt)) {
        connection.rtt = recordRTT(connection.rttSamples, now() - connection.pingAt);
        connection.pingAt = undefined;
      }
    });
    socket.on('message', (data, binary) => receive(connection, data, binary));
    socket.on('error', () => {}); // ws protocol errors are isolated to this connection.
    socket.on('close', () => {
      clearTimeout(connection.authTimer);
      clearTimeout(connection.closeTimer);
      connections.delete(socket);
      const count = (ipCounts.get(ip) ?? 1) - 1;
      if (count) ipCounts.set(ip, count); else ipCounts.delete(ip);
      const { room, peer } = connection;
      if (!room || !peer || peer.socket !== socket || !rooms.has(room.key)) return;
      peer.socket = null;
      peer.ready = false;
      peer.buffering = false;
      peer.expiresAt = now() + config.reservationMs;
      peer.catchingUp = true;
      // Everyone else keeps watching; a returning viewer catches up to the room.
      continueIfReady(room);
      if (!closing) broadcast(room);
    });
  });

  function startTimers() {
    maintenance = setInterval(() => {
      const time = now();
      for (const room of rooms.values()) {
        if (expireRoom(room, time)) continue;
        if (time - room.lastSnapshot >= (room.state.paused ? config.pausedSnapshotMs : config.playingSnapshotMs)) broadcast(room);
      }
    }, config.maintenanceMs);
    heartbeat = setInterval(() => {
      for (const connection of connections.values()) {
        if (!connection.alive) {
          // The ping sent right after join/resume gets a full interval to come back, like on the Mac host.
          if (connection.pingAt === undefined || now() - connection.pingAt >= config.heartbeatMs) connection.socket.terminate();
          continue;
        }
        ping(connection);
      }
    }, config.heartbeatMs);
    maintenance.unref(); heartbeat.unref();
  }
  function listen() {
    if (closing) return Promise.reject(new Error('Server is closing'));
    if (!listenPromise) listenPromise = new Promise((resolve, reject) => {
      const onError = error => { server.off('listening', onListening); listenPromise = null; reject(error); };
      const onListening = () => { server.off('error', onError); startTimers(); resolve(server.address()); };
      server.once('error', onError); server.once('listening', onListening); server.listen(port, host);
    });
    return listenPromise;
  }
  function close() {
    if (closePromise) return closePromise;
    closing = true;
    clearInterval(maintenance); clearInterval(heartbeat);
    for (const room of [...rooms.values()]) closeRoom(room, 'shutdown');
    for (const connection of connections.values()) {
      clearTimeout(connection.authTimer);
      closeSocket(connection.socket, 1001, 'Server shutdown');
    }
    closePromise = (async () => {
      // A close racing initial listen must wait until the handle actually exists.
      if (listenPromise) await listenPromise.catch(() => {});
      clearInterval(maintenance); clearInterval(heartbeat);
      await Promise.all([
        new Promise(resolve => wss.close(resolve)),
        new Promise(resolve => {
          if (!server.listening) { resolve(); return; }
          server.close(resolve);
          server.closeIdleConnections();
          server.closeAllConnections();
        }),
      ]);
      ipCounts.clear(); rooms.clear();
    })();
    return closePromise;
  }
  return { server, httpServer: server, wss, listen, address: () => server.address(), close, getMetrics };
}
