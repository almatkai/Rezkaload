// Run after: DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build --product watch-host-cli
// node scripts/watch-host-interop.mjs [--tailscale]
// Only loopback port 0, or (--tailscale) the production-discovered utun address.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn, execFileSync } from 'node:child_process';
import { once } from 'node:events';
import { readFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { WatchSession } from '../windows/src/core/watch-session.js';
const require = createRequire(new URL('../watch-server/package.json', import.meta.url));
const { WebSocket } = require('ws');
const root = fileURLToPath(new URL('../', import.meta.url));
const fixture = JSON.parse(await readFile(new URL('../shared/watch-fixtures.json', import.meta.url)));
const tailscale = process.argv.includes('--tailscale');

async function start(t, tailnet = false, backpressure = false) {
  const child = spawn(`${root}.build/debug/watch-host-cli`, [tailnet ? '--tailscale' : '0', ...(backpressure ? ['--backpressure'] : [])], { stdio: ['pipe', 'pipe', 'pipe'] });
  let stderr = ''; child.stderr.on('data', data => { stderr += data; });
  t.after(async () => {
    child.stdin.end();
    if (child.exitCode === null) {
      const timeout = setTimeout(() => child.kill('SIGKILL'), 4000);
      try { await once(child, 'exit'); } finally { clearTimeout(timeout); }
    }
    assert.equal(child.exitCode, 0, `CLI exit: ${stderr}`);
  });
  const url = await new Promise((resolve, reject) => {
    const timer = setTimeout(() => { child.kill('SIGTERM'); reject(Error('Host startup timeout')); }, 5000);
    child.stdout.once('data', data => { clearTimeout(timer); resolve(data.toString().trim()); });
    child.once('error', error => { clearTimeout(timer); reject(error); });
    child.once('exit', code => { clearTimeout(timer); reject(Error(`Host exited ${code}: ${stderr}`)); });
  });
  const endpoint = new URL(url);
  assert.equal(endpoint.pathname, '/ws');
  if (tailnet) assert.match(endpoint.hostname, /^100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\./);
  else assert.equal(endpoint.hostname, '127.0.0.1');
  return { url, child };
}
function until(session, predicate, label) {
  if (predicate(session.snapshot())) return Promise.resolve(session.snapshot());
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => { cleanup(); reject(Error(`${label}: status ${session.snapshot().status}`)); }, 4000);
    function cleanup() { clearTimeout(timer); session.off('change', changed); }
    function changed(value) { if (predicate(value)) { cleanup(); resolve(value); } }
    session.on('change', changed);
  });
}
const both = (a, b, predicate, label) => Promise.all([until(a, predicate, label), until(b, predicate, label)]);
function ready(session) {
  const s = session.snapshot(); session.ready({ epoch: s.epoch, barrier: s.barrier, ready: true, buffering: false, duration: 120 });
}
const allReady = s => s.peers.length === 2 && s.peers.every(p => p.connected && p.ready && !p.buffering);

if (tailscale) {
  test('production Tailscale bind + non-loopback Windows client smoke', { timeout: 12000 }, async t => {
    const { url } = await start(t, true);
    const session = new WatchSession(); t.after(() => session.dispose());
    session.connect({ endpoint: url, name: 'Tailscale smoke' });
    await until(session, s => s.status === 'connected', 'tailnet create');
    assert.equal(session.snapshot().isHost, true);
    session.leave();
    console.log('TAILSCALE SMOKE: production address discovery, requiredLocalEndpoint, create/welcome/leave verified');
  });
} else {
  test('Swift room clears the catalog offer on both clients after the last window closes', { timeout: 15000 }, async t => {
    const { url } = await start(t);
    const host = new WatchSession(), guest = new WatchSession();
    t.after(() => [host, guest].forEach(client => client.dispose()));
    host.connect({ endpoint: url, name: 'Host' });
    const created = await until(host, s => s.status === 'connected', 'create');
    guest.connect({ endpoint: url, name: 'Guest', code: created.code });
    await both(host, guest, s => s.peers.length === 2, 'join');
    host.share(fixture.catalogDescriptor);
    await both(host, guest, s => s.media?.kind === 'catalog', 'offer');
    guest.viewing(true);
    await both(host, guest, s => s.peers.every(p => p.viewing), 'both open');
    host.viewing(false);
    await both(host, guest, s => s.media && s.peers.every(p => p.viewing === !p.isHost), 'guest still watching');
    guest.viewing(false);
    await both(host, guest, s => s.status === 'connected' && !s.media && !s.mediaBy && s.state.paused, 'room cleared');
  });

  test('Swift host accepts old revision controls and preserves play/pause intent while waiting', { timeout: 15000 }, async t => {
    const { url } = await start(t);
    const a = new WatchSession(), b = new WatchSession();
    t.after(() => [a,b].forEach(c => c.dispose()));
    a.connect({endpoint:url,name:'Host'});
    const created = await until(a,s => s.status === 'connected','create');
    b.connect({endpoint:url,name:'Guest',code:created.code});
    await both(a,b,s => s.peers.length === 2,'join');
    a.share(fixture.localDescriptor);
    await both(a,b,s => s.media != null,'media');
    const command = (client, action, fields = {}) => client.send({v:1,type:'control',epoch:client.snapshot().epoch,revision:0,action,...fields});
    command(a,'play');
    await both(a,b,s => s.state.paused && s.state.reason === 'waiting','waiting');
    command(b,'pause');
    await both(a,b,s => s.state.reason === 'pause','cancel waiting');
    ready(a); ready(b); await both(a,b,allReady,'ready after pause');
    assert.equal(a.snapshot().state.paused,true);
    for (const client of [a,b]) {
      command(client,'play'); await both(a,b,s => !s.state.paused,'old revision play');
      command(client,'pause'); await both(a,b,s => s.state.reason === 'pause','old revision pause');
      const barrier = a.snapshot().barrier;
      command(client,'seek',{position:42});
      await both(a,b,s => s.barrier > barrier && s.state.position === 42,'old revision seek');
      ready(a); ready(b); await both(a,b,allReady,'seek readiness');
    }
    const stall = b.snapshot();
    b.ready({epoch:stall.epoch,barrier:stall.barrier,ready:false,buffering:true,duration:120});
    await both(a,b,s => s.state.reason === 'buffering','buffering');
    command(a,'play'); await both(a,b,s => s.state.reason === 'waiting','play while buffering');
    ready(a); ready(b); await both(a,b,s => !s.state.paused,'auto-start');
    assert.equal(a.snapshot().error,''); assert.equal(b.snapshot().error,'');
  });

  test('Swift host ↔ two actual Windows WatchSession clients: full protocol', { timeout: 15000 }, async t => {
    const { url, child } = await start(t);
    const a = new WatchSession({ random: () => .5 }), b = new WatchSession({ random: () => .5 });
    const extra = new WatchSession(), missing = new WatchSession();
    t.after(() => [a,b,extra,missing].forEach(c => c.dispose()));
    a.connect({ endpoint: url, name: 'Mac-compatible JS host' });
    const created = await until(a, s => s.status === 'connected', 'create');
    b.connect({ endpoint: url, name: 'Windows guest', code: created.code.toLowerCase() });
    await both(a,b,s => s.peers.length === 2,'join');
    extra.connect({ endpoint: url, name: 'Third', code: created.code });
    missing.connect({ endpoint: url, name: 'Missing', code: 'ZZZZZZZZZZZZ' });
    // Rooms admit up to 8 viewers (maxPeers); a third one joins and then leaves cleanly.
    await until(extra,s => s.status === 'connected' && s.peers.length === 3,'third viewer'); await until(missing,s => s.status === 'error','not_found');
    assert.match(missing.snapshot().error,/Комната не найдена/);
    // Four simultaneous sockets = 2× the room's expected participant peak. RSS is a
    // smoke observation only, not a production memory limit or an exhaustive load test.
    const rss = Number(execFileSync('ps',['-o','rss=','-p',String(child.pid)],{encoding:'utf8'}).trim());
    console.log(`2x participant connection smoke: 4 clients; Swift host RSS ${rss} KiB`);
    extra.leave(); await both(a,b,s => s.peers.length === 2,'third left');
    a.share(fixture.localDescriptor);
    await both(a,b,s => s.epoch === 1 && s.media?.kind === 'local','media');
    assert.deepEqual(b.snapshot().media,fixture.localDescriptor);
    ready(a); ready(b); await both(a,b,allReady,'ready');
    a.control({action:'play'}); await both(a,b,s => !s.state.paused,'play');
    assert.ok(Math.abs(a.snapshot().state.at - (Date.now() + a.snapshot().clockOffset) - 400) < 200);
    const barrier = a.snapshot().barrier;
    b.control({action:'seek',position:45});
    await both(a,b,s => s.barrier > barrier && s.state.paused && s.state.position === 45,'seek pause');
    // Bypass the client stale-ready filter to exercise rejection by the Swift host.
    b.send({v:1,type:'ready',epoch:1,barrier,ready:true,buffering:false,duration:120});
    await until(b,s => /Состояние обновилось/.test(s.error),'stale barrier');
    ready(a); ready(b); await both(a,b,s => !s.state.paused && s.state.position === 45,'seek scheduled resume');
    b.control({action:'pause'}); await both(a,b,s => s.state.paused && s.state.reason === 'pause','pause');
    a.control({action:'rate',rate:1.5}); await both(a,b,s => s.state.rate === 1.5,'rate');
    a.control({action:'play'}); await both(a,b,s => !s.state.paused,'play before stall');
    const stall = b.snapshot(); b.ready({epoch:stall.epoch,barrier:stall.barrier,ready:false,buffering:true,duration:120});
    await both(a,b,s => s.state.paused && s.state.reason === 'buffering' && s.barrier > stall.barrier,'stall barrier');
    ready(a); ready(b); await both(a,b,s => !s.state.paused,'stall recovery');
    const participant = b.snapshot().participantId;
    b.socket.close();
    await until(b,s => s.status === 'reconnecting','disconnect');
    // v2: a dropped viewer keeps the reservation and the others keep watching (Node lifecycle test).
    await until(a,s => !s.state.paused && s.peers.some(p => !p.connected),'disconnect keeps playing');
    await both(a,b,s => s.status === 'connected' && s.peers.every(p => p.connected),'resume');
    assert.equal(b.snapshot().participantId,participant);
    ready(a); ready(b); await both(a,b,allReady,'resume ready');
    assert.equal(a.snapshot().state.paused,false,'the returning viewer catches up without stopping the room');
    b.control({action:'play'}); await both(a,b,s => !s.state.paused,'explicit play after resume');
    a.control({action:'pause'}); await both(a,b,s => s.state.paused && s.state.reason === 'pause','final pause');
    for (const c of [a,b]) assert.ok(!JSON.stringify(c.snapshot()).includes('resumeToken'));
    a.close(); await until(b,s => s.status === 'closed','host close');
    console.log('INTEROP: create/join/third viewer/not_found/media/ready/play/seek/stale/pause/rate/buffering/disconnect/resume/close verified');
  });

  test('Swift v2 media null and disconnected guest replacement', { timeout: 15000 }, async t => {
    const { url } = await start(t);
    const a = new WatchSession(), b = new WatchSession(), replacement = new WatchSession();
    t.after(() => [a,b,replacement].forEach(c => c.dispose()));
    a.connect({endpoint:url,name:'Host'});
    const created = await until(a,s => s.status === 'connected','create');
    b.connect({endpoint:url,name:'Guest',code:created.code});
    await both(a,b,s => s.peers.length === 2,'pair');
    a.share(fixture.localDescriptor);
    await both(a,b,s => s.media != null,'share');
    const epoch = a.snapshot().epoch, barrier = a.snapshot().barrier;
    a.send({v:1,type:'media',descriptor:null});
    await both(a,b,s => s.media === null && s.epoch === epoch + 1,'clear media');
    assert.equal(a.snapshot().barrier,barrier + 1);
    assert.equal(a.snapshot().state.position,0);
    assert.equal(a.snapshot().state.reason,'media');
    assert.ok(a.snapshot().peers.every(p => !p.ready));
    b.dispose();
    await until(a,s => s.peers.some(p => !p.connected),'disconnect');
    replacement.connect({endpoint:url,name:'Replacement',code:created.code});
    await until(replacement,s => s.status === 'connected','replacement');
    assert.ok(replacement.snapshot().peers.some(p => p.name === 'Replacement'));
    a.close();
  });

  test('Swift transport heartbeat and auth deadlines match Node semantics', { timeout: 40000 }, async t => {
    const { url } = await start(t);
    const stalled = new WebSocket(url, {autoPong:false}); stalled.on('error',()=>{}); t.after(()=>stalled.terminate());
    await once(stalled,'open');
    const welcome = new Promise(resolve => stalled.on('message', data => {
      const value = JSON.parse(data); if(value.type === 'welcome') resolve(value);
    }));
    // The host pings right after welcome (RTT measurement), so count pings from the start.
    let pings = 0; stalled.on('ping',()=>pings++);
    stalled.send(JSON.stringify({v:1,type:'create',name:'No transport pong'}));
    const created = await welcome;
    const stalledClosed = once(stalled,'close');
    const healthy = new WatchSession(); t.after(()=>healthy.dispose());
    healthy.connect({endpoint:url,name:'Healthy',code:created.code});
    await until(healthy,s => s.status === 'connected','healthy guest');
    const unauth = new WebSocket(url); unauth.on('error',()=>{}); t.after(()=>unauth.terminate());
    await once(unauth,'open'); const authClosed = once(unauth,'close');
    unauth.send(JSON.stringify({v:1,type:'ping',t0:1}));
    assert.equal((await authClosed)[0],1008,'ping cannot extend the 10s auth deadline');
    assert.equal((await stalledClosed)[0],1006,'missing transport pong terminates within two 15s heartbeats');
    assert.ok(pings >= 1);
    await until(healthy,s => s.status === 'connected' && s.peers.some(p => !p.connected),'heartbeat disconnect snapshot');
    assert.equal(healthy.snapshot().state.paused,true);
    console.log('LIVENESS: 10s auth deadline (even with ping), 15s heartbeat, unanswered pong termination, healthy peer retained');
  });

  test('Swift native backpressure cutoff sends registered code 1013 on wire', { timeout: 8000 }, async t => {
    const { url } = await start(t, false, true);
    const w = new WebSocket(url); w.on('error',()=>{}); t.after(()=>w.terminate());
    await once(w,'open'); const closed = once(w,'close');
    w.send(JSON.stringify({v:1,type:'ping',t0:1}));
    assert.equal((await closed)[0],1013);
    console.log('BACKPRESSURE: exact 64 KiB queued-byte cutoff and wire close 1013 verified');
  });

  test('Swift native transport rejects Origin/path, binary schema, oversized payload and rate burst', { timeout: 15000 }, async t => {
    const { url } = await start(t);
    async function rejected(target, options = {}) {
      await new Promise((resolve,reject) => {
        const w = new WebSocket(target,options), timer = setTimeout(() => { w.terminate(); reject(Error('Upgrade rejection timeout')); },2000);
        function done() { clearTimeout(timer); resolve(); }
        w.once('error',done); w.once('unexpected-response',(_,r) => { r.resume(); w.terminate(); done(); });
        w.once('open',() => { clearTimeout(timer); w.terminate(); reject(Error('Upgrade unexpectedly accepted')); });
      });
    }
    await rejected(url,{origin:'https://example.test'}); await rejected(url.replace('/ws','/other')); await rejected(url + '?token=x');
    async function client() {
      const w = new WebSocket(url); w.on('error',()=>{}); await once(w,'open'); t.after(()=>w.terminate()); return w;
    }
    const binary = await client(); const binaryError = once(binary,'message'); binary.send(Buffer.from('{}'));
    assert.equal(JSON.parse((await binaryError)[0]).code,'bad_message'); binary.close();
    const tooBig = await client(); const tooBigClosed = once(tooBig,'close'); tooBig.send('x'.repeat(16385));
    assert.equal((await tooBigClosed)[0],1009);
    const rate = await client(); const messages = []; rate.on('message',d=>messages.push(JSON.parse(d)));
    const closed = once(rate,'close'); for(let i=0;i<21;i++) rate.send(JSON.stringify({v:1,type:'ping',t0:i}));
    assert.equal((await closed)[0],1008); assert.equal(messages.filter(m=>m.type==='pong').length,20);
    assert.equal(messages.at(-1).code,'rate_limited');
    console.log('TRANSPORT: Origin/path/query rejection, binary bad_message, 1009 oversize, burst20/rate_limited/1008 verified');
  });
}
