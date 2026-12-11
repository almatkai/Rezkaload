import test from 'node:test';
import assert from 'node:assert/strict';
import net from 'node:net';
import { startDelay, recordRTT } from '../server.js';
import { fixtures, prepared, setup, catalog } from './helpers.js';

test('speed: start delays match the shared fixture, including unknown measurements and configured ceiling', () => {
  for (const example of fixtures.startDelay.cases) assert.equal(startDelay(example.rtts), example.expectedMs, example.name);
  assert.equal(startDelay([1, 10], 0), 0);
  assert.equal(startDelay([null], 20), 20);
  assert.equal(startDelay([180], 300), 300);
  assert.equal(startDelay([10], 600), 250);
  assert.equal(startDelay([null], 600), 400);
});

test('speed: RTT smooths by minimum of last four, not lifetime minimum or average', () => {
  const samples = [];
  assert.equal(recordRTT(samples, 20), 20);
  for (const value of [100, 80, 120]) assert.equal(recordRTT(samples, value), 20);
  assert.equal(recordRTT(samples, 90), 80); assert.equal(samples.length, 4);
  assert.equal(recordRTT(samples, 30), 30);
});

test('speed: ws TCP sockets explicitly use noDelay; join and resume immediately send measurable ping frames', async t => {
  const calls = [];
  const original = net.Socket.prototype.setNoDelay;
  t.mock.method(net.Socket.prototype, 'setNoDelay', function (value) { calls.push([this, value]); return original.call(this, value); });
  const env = await setup(t);
  const host = await env.client();
  const hostPing = new Promise(resolve => host.ws.once('ping', resolve));
  const welcome = await host.request('create', { name: 'host' }, 'welcome');
  assert.ok((await hostPing).length > 0);
  const guest = await env.client();
  const joinedPing = new Promise(resolve => guest.ws.once('ping', resolve));
  const joined = await guest.request('join', { code: welcome.code, name: 'guest' }, 'welcome');
  await joinedPing;
  for (const ws of env.app.wss.clients) assert.ok(calls.some(([socket, value]) => socket === ws._socket && value === true));
  const disconnected = new Promise(resolve => env.app.wss.clients.forEach(ws => { if (ws !== [...env.app.wss.clients][0]) ws.once('close', resolve); }));
  guest.ws.terminate(); await guest.closed; await disconnected;
  const resumed = await env.client();
  const resumePing = new Promise(resolve => resumed.ws.once('ping', resolve));
  await resumed.request('resume', { code: welcome.code, participantId: joined.participantId, resumeToken: joined.resumeToken }, 'welcome');
  assert.ok((await resumePing).length > 0);
});

test('speed: fast measured play, ready continuation and running rate changes use the 250 ms floor', async t => {
  const { host, guest, state } = await prepared(t);
  let s = await host.control(state, 'play');
  assert.ok(Math.abs(s.state.at - s.serverTime - 250) < 30);
  s = await host.control(s, 'rate', { rate: 1.25 });
  assert.ok(Math.abs(s.state.at - s.serverTime - 250) < 30);
  s = await host.control(s, 'seek', { position: 30 });
  s = await host.ready(s); s = await guest.ready(s);
  assert.equal(s.state.paused, false);
  assert.ok(Math.abs(s.state.at - s.serverTime - 250) < 30);
});

test('speed: unknown peer measurement keeps 400 ms, delayed pong raises delay, catching-up peers do not count', async t => {
  const env = await setup(t, { messagesPerSecond: 1000, messageBurst: 1000 });
  const host = await env.client();
  const welcome = await host.request('create', { name: 'host' }, 'welcome');
  const guest = await env.client({ autoPong: false });
  let pong;
  const ping = new Promise(resolve => guest.ws.once('ping', data => { pong = data; resolve(); }));
  await guest.request('join', { code: welcome.code, name: 'guest' }, 'welcome'); await ping;
  let s = await host.request('media', { descriptor: catalog });
  s = await host.ready(s); s = await guest.ready(s);
  s = await host.control(s, 'play');
  assert.ok(Math.abs(s.state.at - s.serverTime - 400) < 30, 'guest has no RTT yet');
  // Measure a real delayed ping without wall-clock polling; the test awaits the pong write.
  await new Promise((resolve, reject) => setTimeout(() => guest.ws.pong(pong, error => error ? reject(error) : resolve()), 140));
  s = await guest.control(s, 'rate', { rate: 1.1 });
  assert.ok(s.state.at - s.serverTime >= 280 && s.state.at - s.serverTime <= 401, 'scheduled start incorporates delayed pong');
  const newcomer = await env.client({ autoPong: false });
  await newcomer.request('join', { code: welcome.code, name: 'catching-up' }, 'welcome');
  s = await host.control(s, 'rate', { rate: 1.2 });
  assert.ok(s.state.at - s.serverTime < 400, 'unmeasured catching-up newcomer is excluded');
});

test('speed: heartbeat sends fresh ping measurements as well as liveness probes', async t => {
  const env = await setup(t, { heartbeatMs: 30 });
  const client = await env.client();
  const pings = [];
  const measured = new Promise(resolve => client.ws.on('ping', data => { pings.push(data.toString()); if (pings.length >= 3) resolve(); }));
  await client.request('create', { name: 'host' }, 'welcome');
  await measured;
  assert.equal(new Set(pings).size, pings.length);
});

test('speed: a heartbeat shortly after the join ping keeps a live viewer; a viewer that never answers is dropped', async t => {
  const env = await setup(t, { heartbeatMs: 100 });
  const host = await env.client();
  const welcome = await host.request('create', { name: 'host' }, 'welcome');
  // Join ~70 ms after a heartbeat tick and answer the join ping 60 ms late: the next tick falls
  // between that ping and its pong. A live viewer must survive it.
  const late = await env.client({ autoPong: false });
  let armed = false, joining = null;
  late.ws.on('message', data => { if (JSON.parse(data.toString()).type === 'welcome') armed = true; });
  late.ws.on('ping', data => {
    const delay = armed ? 60 : 0; armed = false;
    setTimeout(() => { if (late.ws.readyState === 1) late.ws.pong(data); }, delay);
    joining ??= new Promise(resolve => setTimeout(resolve, 70))
      .then(() => late.request('join', { code: welcome.code, name: 'late' }, 'welcome'));
  });
  await new Promise(resolve => { const check = () => joining ? resolve() : setTimeout(check, 10); check(); });
  await joining;
  const silent = await env.client({ autoPong: false });
  await silent.request('join', { code: welcome.code, name: 'silent' }, 'welcome');
  const dropped = await Promise.race([silent.closed.then(() => true), new Promise(resolve => setTimeout(() => resolve(false), 1500))]);
  assert.equal(dropped, true, 'a viewer without pongs is terminated');
  assert.equal(late.ws.readyState, 1, 'a late first pong within one interval does not drop the viewer');
});
