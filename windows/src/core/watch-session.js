import { EventEmitter } from 'node:events';
import { createHash } from 'node:crypto';
import { open } from 'node:fs/promises';
import * as wire from './watch-protocol.js';

// The Mac host binds 47631 and falls back to the next free port up to 47640, so a saved
// invitation can point at a port the room no longer uses after a host restart.
export const HOST_PORTS = Array.from({ length: 10 }, (_, i) => 47631 + i);

// Node's WebSocket hides the socket error behind an ErrorEvent; dig out the useful part.
export function socketErrorReason(event) {
  const error = event?.error;
  let current = error, codes = [];
  for (let depth = 0; current && depth < 4; depth++) {
    if (current.code) codes.push(current.code);
    current = current.cause;
  }
  const message = String(error?.cause?.message ?? error?.message ?? event?.message ?? '').slice(0, 160);
  return [codes[codes.length - 1] ?? '', message].filter(Boolean).join(' ') || 'unknown';
}

export async function localFingerprint(file) {
  const f = await open(file, 'r');
  try {
    const {size} = await f.stat();
    const length = Math.min(1048576,size);
    const hash = createHash('sha256').update(`rezkaload-local-v1:${size}:`);
    for (const position of [0,Math.floor(Math.max(0,size-1048576)/2),Math.max(0,size-1048576)]) {
      const data = Buffer.alloc(length);
      let read = 0;
      while (read < length) {
        const result = await f.read(data,read,length-read,position+read);
        if (!result.bytesRead) throw Error('Файл изменился во время проверки');
        read += result.bytesRead;
      }
      hash.update(data);
    }
    if ((await f.stat()).size !== size) throw Error('Файл изменился во время проверки');
    return hash.digest('hex');
  } finally { await f.close(); }
}
export class WatchSession extends EventEmitter {
  constructor({WebSocket = globalThis.WebSocket, now = Date.now, random = Math.random, probe = null} = {}) {
    super(); Object.assign(this,{WebSocket,now,random,probe,status:'idle',attempt:0,offset:0,samples:[],generation:0});
  }
  // Explicit allow-list: the resume credential never crosses IPC.
  snapshot() {
    return structuredClone({status:this.status,error:this.message??'',errorCode:this.errorCode??'',code:this.room?.code??null,participantId:this.identity?.participantId??null,isHost:this.identity?.isHost??false,epoch:this.room?.epoch??0,barrier:this.room?.barrier??0,media:this.room?.media??null,mediaBy:this.room?.mediaBy??null,state:this.room?.state??null,peers:this.room?.peers??[],lastControl:this.room?.lastControl??null,clockOffset:this.offset});
  }
  changed() { this.emit('change',this.snapshot()); }
  connect({endpoint,name,code} = {}) {
    if (!['idle','closed','error'].includes(this.status)) throw Error('Сначала выйдите из текущей комнаты');
    const url = wire.endpoint(endpoint), displayName = wire.boundedText(name,80);
    const normalized = code ? wire.roomCode(code) : null;
    this.dispose(); this.room = null; this.identity = null; this.samples=[]; this.offset=0; this.message=''; this.errorCode=''; this.attempt=0; this.probed=false;
    this.url=url; this.auth={v:1,type:normalized?'join':'create',name:displayName,...(normalized?{code:normalized}:{})};
    this.stopped=false; this.open(false);
    return this.snapshot();
  }
  open(resume) {
    const generation = ++this.generation;
    this.status = resume ? 'reconnecting' : 'connecting'; this.changed();
    let socket; this.lastReason='';
    try { socket = new this.WebSocket(this.url); } catch (error) { this.lastReason=socketErrorReason({error}); this.failed(generation); return; }
    this.socket=socket;
    this.deadline=setTimeout(()=>{ if (generation===this.generation) { this.lastReason='timeout 10s'; socket.close(); this.failed(generation); } },10000);
    socket.addEventListener('open',()=>{
      if (generation!==this.generation) return;
      this.send(resume?{v:1,type:'resume',code:this.room.code,participantId:this.identity.participantId,resumeToken:this.identity.resumeToken}:this.auth);
    });
    socket.addEventListener('message',event=>{
      if (generation!==this.generation) return;
      try { this.receive(event.data); } catch { this.terminal('Некорректный ответ сервера'); }
    });
    socket.addEventListener('close',event=>{
      if (generation===this.generation && !this.lastReason && event?.code && event.code!==1000) this.lastReason=`close ${event.code}${event.reason?` ${String(event.reason).slice(0,80)}`:''}`;
      this.failed(generation);
    });
    socket.addEventListener('error',event=>{ if (generation===this.generation) this.lastReason=socketErrorReason(event); /* close/deadline owns retry */ });
  }
  send(value) {
    if (this.socket?.readyState !== 1) throw Error('Нет связи с комнатой');
    const json=JSON.stringify(value);
    if (Buffer.byteLength(json)>16384 || this.socket.bufferedAmount + Buffer.byteLength(json)>65536) throw Error('Перегрузка соединения');
    this.socket.send(json);
  }
  receive(data) {
    if (typeof data!=='string' || Buffer.byteLength(data)>16384) throw Error('payload');
    const value=JSON.parse(data);
    if(value.v!==1) throw Error('version');
    if (value.type==='welcome' || value.type==='snapshot') {
      if (value.type === 'snapshot' && !this.identity) throw Error('unauthenticated snapshot');
      if (value.type === 'welcome' && !['connecting','reconnecting'].includes(this.status)) throw Error('unexpected welcome');
      const next=wire.snapshot(value);
      if(this.room && (next.epoch<this.room.epoch || next.epoch===this.room.epoch && (next.state.revision<this.room.state.revision || next.barrier<this.room.barrier))) return;
      if(value.type==='welcome') {
        if(typeof value.resumeToken!=='string' || !/^[A-Za-z0-9_-]{43}$/.test(value.resumeToken) || typeof value.isHost!=='boolean') throw Error('auth');
        this.identity={participantId:wire.boundedText(value.participantId,128),resumeToken:value.resumeToken,isHost:value.isHost};
        clearTimeout(this.deadline); this.attempt=0; this.status='connected'; this.message=''; this.errorCode='';
        this.startClock();
      }
      if(!this.samples.length) this.offset=next.serverTime-this.now();
      this.room=next; this.changed(); return;
    }
    if(value.type==='pong') {
      if(!this.pings?.delete(value.t0)) return;
      const receivedAt = this.now();
      const rtt=receivedAt-value.t0;
      if(rtt<0||rtt>10000) return;
      wire.finite(value.serverTime,0,Number.MAX_SAFE_INTEGER);
      this.samples.push({rtt,offset:value.serverTime-(value.t0+receivedAt)/2}); this.samples=this.samples.slice(-16);
      this.offset=[...this.samples].sort((a,b)=>a.rtt-b.rtt)[0].offset; this.changed(); return;
    }
    if(value.type==='closed') { this.dispose(); this.identity=null; this.status='closed'; this.message='Комната закрыта'; this.errorCode='closed'; this.changed(); return; }
    if(value.type==='error') {
      this.errorCode=['bad_message','not_found','full','forbidden','stale','not_ready','rate_limited','capacity','mismatch'].includes(value.code)?value.code:'error';
      this.message=({not_found:'Комната не найдена. Создайте новую.',full:'Комната заполнена',forbidden:'Действие недоступно',mismatch:'Длительности видео не совпадают',not_ready:'Ожидаем готовности обоих участников',stale:'Состояние обновилось. Повторите действие.',rate_limited:'Слишком много команд'})[value.code]??'Сервер отклонил действие';
      if(['not_found','full','forbidden','capacity','bad_message'].includes(value.code) && this.status!=='connected') this.terminal(this.message, this.errorCode);
      else this.changed();
      return;
    }
    throw Error('type');
  }
  // Clock sync: a short burst right after (re)connecting, then 1 Hz. The offset is the sample with
  // the lowest RTT of the last 16, so queueing delay cannot bias the shared timeline.
  startClock() {
    clearInterval(this.clockTimer); clearTimeout(this.burstTimer); this.pings=new Set();
    const generation=this.generation; let burst=0;
    const next=()=>{ if(generation!==this.generation) return; this.ping(); if(++burst<5) this.burstTimer=setTimeout(next,200); };
    next(); this.clockTimer=setInterval(()=>this.ping(),1000);
  }
  ping() {
    try { const t0=this.now(); this.pings.add(t0); if(this.pings.size>16) this.pings.delete(this.pings.values().next().value); this.send({v:1,type:'ping',t0}); } catch { /* deadline/close handles transport */ }
  }
  failed(generation) {
    if(generation!==this.generation || this.stopped) return;
    ++this.generation; clearTimeout(this.deadline); clearInterval(this.clockTimer); clearTimeout(this.burstTimer);
    this.socket?.close();
    const target = new URL(this.url), tailnet = wire.isTailscaleHost(target.hostname), port = Number(target.port || 80);
    this.emit('diagnostic', { event: 'connect-failed', phase: this.identity ? 'resume' : 'join', host: target.hostname, port, attempt: this.attempt, reason: this.lastReason || 'closed' });
    // First join failed: the room may have moved to a neighbouring port. Probe them all at once.
    if(!this.identity && !this.probed && this.probe && HOST_PORTS.includes(port)) {
      this.probed=true;
      const probing=this.generation;
      this.probe(target.hostname, HOST_PORTS.filter(p=>p!==port)).then(found=>{
        if(probing!==this.generation || this.stopped) return;
        this.emit('diagnostic', { event: 'port-probe', host: target.hostname, from: port, found: found ?? null });
        if(!found) { this.terminal(tailnet ? wire.TAILSCALE_CONNECTION_ERROR : 'Связь потеряна. Подключитесь заново.', 'unreachable'); return; }
        target.port=String(found); this.url=target.href;
        this.emit('endpoint', this.url);
        this.open(false);
      }, ()=>{ if(probing===this.generation && !this.stopped) this.terminal(tailnet ? wire.TAILSCALE_CONNECTION_ERROR : 'Связь потеряна. Подключитесь заново.', 'unreachable'); });
      return;
    }
    if(!this.identity || this.attempt>=5) { this.terminal(tailnet ? wire.TAILSCALE_CONNECTION_ERROR : 'Связь потеряна. Подключитесь заново.', 'unreachable'); return; }
    this.status='reconnecting'; this.message=tailnet ? wire.TAILSCALE_CONNECTION_ERROR : 'Связь потеряна'; this.changed();
    const delay=Math.min(8000,500*2**this.attempt++)*(.75+this.random()*.5);
    this.retryTimer=setTimeout(()=>this.open(true),delay);
  }
  terminal(message, code='error') { this.dispose(); this.identity=null; this.status='error'; this.message=message; this.errorCode=code; this.changed(); }
  dispose() { this.stopped=true; ++this.generation; clearTimeout(this.retryTimer); clearTimeout(this.deadline); clearInterval(this.clockTimer); clearTimeout(this.burstTimer); this.pings?.clear(); this.socket?.close(); this.socket=null; }
  requireRoom() { if(this.status!=='connected'||!this.room) throw Error('Нет связи с комнатой'); }
  // v2: null removes the media from the room («Смотреть одному»).
  share(value, position) { this.requireRoom(); this.send({v:1,type:'media',descriptor:value===null?null:wire.descriptor(value),...(position == null ? {} : {position:wire.finite(position,0,604800)})}); }
  // `revision` is the last state the player had shown: a play sent before it saw a peer's pause undoes that pause.
  control(value) {
    this.requireRoom();
    const seen = Number.isSafeInteger(value?.revision) && value.revision >= 0 && value.revision <= this.room.state.revision ? value.revision : this.room.state.revision;
    this.send({v:1,type:'control',epoch:this.room.epoch,revision:seen,...wire.control(value)});
  }
  ready(value) { this.requireRoom(); const r=wire.ready(value); if(r.epoch!==this.room.epoch||r.barrier!==this.room.barrier) return; this.send({v:1,type:'ready',...r}); }
  // The film's window is open on this device (true) or was closed (false).
  viewing(value) { this.requireRoom(); this.send({v:1,type:'viewing',epoch:this.room.epoch,viewing:value===true}); }
  leave() { try { this.send({v:1,type:'leave'}); } catch {} this.dispose(); this.room=null; this.identity=null; this.status='idle'; this.message=''; this.errorCode=''; this.changed(); }
  close() { this.requireRoom(); if(!this.identity.isHost) throw Error('Только создатель может закрыть комнату'); this.send({v:1,type:'close'}); this.dispose(); this.identity=null; this.status='closed'; this.changed(); }
}
