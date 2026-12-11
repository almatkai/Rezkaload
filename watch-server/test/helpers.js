import assert from 'node:assert/strict';
import { once } from 'node:events';
import { readFile } from 'node:fs/promises';
import { WebSocket } from 'ws';
import { createWatchServer } from '../server.js';

export const fixtures = JSON.parse(await readFile(new URL('../../shared/watch-fixtures.json', import.meta.url), 'utf8'));
export const catalog = fixtures.catalogDescriptor;
export const local = fixtures.localDescriptor;
let probe = 0;

export class Client {
  constructor(url, options) {
    this.ws = new WebSocket(url, options);
    this.messages = [];
    this.waiters = new Set();
    this.closed = new Promise(resolve => this.ws.once('close', (code, reason) => resolve({ code, reason: reason.toString() })));
    this.ws.on('error', () => {});
    this.ws.on('message', data => {
      const message = JSON.parse(data.toString());
      if (message.type === 'welcome') this.participantId = message.participantId;
      this.messages.push(message);
      for (const check of this.waiters) check();
    });
  }
  async open() { await once(this.ws, 'open'); return this; }
  send(type, fields = {}) { this.ws.send(JSON.stringify({ v: 1, type, ...fields })); }
  wait(type, predicate = () => true, from = 0) {
    return new Promise((resolve, reject) => {
      const cleanup = () => { clearTimeout(timer); this.waiters.delete(check); };
      const check = () => {
        const found = this.messages.slice(from).find(message => message.type === type && predicate(message));
        if (found) { cleanup(); resolve(found); }
      };
      const timer = setTimeout(() => { cleanup(); reject(new Error(`Timed out waiting for ${type}; received: ${this.messages.slice(from).map(m => `${m.type}:${m.type === 'error' ? m.code : m.state?.reason ?? ''}`).join(',')}`)); }, 2500);
      this.waiters.add(check);
      check();
    });
  }
  async request(type, fields, responseType = 'snapshot', predicate = () => true) {
    // Flush earlier broadcasts before correlating a command response: different clients'
    // TCP delivery is not globally ordered. A periodic snapshot is not a control ACK.
    const serial = ++probe;
    let mark = this.messages.length;
    this.send('ping', { t0: serial });
    await this.wait('pong', m => m.t0 === serial, mark);
    mark = this.messages.length;
    this.send(type, fields);
    return this.wait(responseType, message => {
      // Every accepted control is acknowledged by the snapshot's lastControl, even a no-op.
      if (responseType === 'snapshot' && type === 'control'
        && !(message.lastControl?.by === this.participantId && message.lastControl.action === fields.action
          && message.lastControl.revision === fields.revision)) return false;
      if (responseType === 'snapshot' && type === 'ready') {
        const peer = message.peers.find(p => p.id === this.participantId);
        if (!peer || peer.buffering !== fields.buffering || peer.ready !== (fields.ready && !fields.buffering)) return false;
      }
      return predicate(message);
    }, mark);
  }
  fail(type, fields, code) { return this.request(type, fields, 'error', message => message.code === code); }
  ready(snapshot, fields = {}) {
    return this.request('ready', { epoch: snapshot.epoch, barrier: snapshot.barrier, ready: true, buffering: false, duration: 120, ...fields });
  }
  control(snapshot, action, fields = {}) {
    return this.request('control', { epoch: snapshot.epoch, revision: snapshot.state.revision, action, ...fields });
  }
}

export async function setup(t, options = {}) {
  const app = createWatchServer({ host: '127.0.0.1', port: 0, ...options });
  assert.equal(app.address(), null, 'factory must not implicitly listen');
  const address = await app.listen();
  assert.equal(address.address, '127.0.0.1');
  assert.ok(address.port > 0);
  const clients = [];
  t.after(async () => {
    for (const client of clients) client.ws.terminate();
    await app.close();
    assert.equal(app.getMetrics().connections, 0);
    assert.equal(app.getMetrics().rooms, 0);
  });
  return {
    app, address, url: `ws://127.0.0.1:${address.port}/ws`,
    async client(wsOptions) {
      const client = new Client(`ws://127.0.0.1:${address.port}/ws`, wsOptions);
      clients.push(client);
      return client.open();
    },
  };
}

export async function pair(t, options = {}) {
  const env = await setup(t, { messagesPerSecond: 1000, messageBurst: 1000, ...options });
  const host = await env.client();
  const welcome = await host.request('create', { name: 'Host' }, 'welcome');
  const guest = await env.client();
  const joined = await guest.request('join', { code: welcome.code.toLowerCase().replaceAll('-', ''), name: 'Guest' }, 'welcome');
  return { ...env, host, guest, welcome, joined };
}

export async function prepared(t, options = {}, descriptor = catalog) {
  const env = await pair(t, options);
  let state = await env.host.request('media', { descriptor });
  state = await env.host.ready(state);
  state = await env.guest.ready(state);
  return { ...env, state };
}

export function assertScheduled(snapshot, delay) {
  assert.equal(snapshot.state.paused, false);
  assert.ok(snapshot.state.at - snapshot.serverTime <= (delay ?? 400) + 1);
  assert.ok(snapshot.state.at - snapshot.serverTime >= (delay ?? 250) - 50);
}
