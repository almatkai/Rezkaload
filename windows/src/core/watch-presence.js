// Who has the room's film open. The room drops the film when the last viewer closes it
// (`viewing` in docs/watch-together-v3.md). Hosts before 2.9.2 send no `viewing` and reject it.
export const watching = peer => peer.connected && peer.viewing !== false;

/** Whose film to offer on this device, or null when nobody else is watching it now. */
export function offerFrom(snapshot) {
  const others = snapshot.peers.filter(peer => peer.id !== snapshot.participantId);
  const sender = others.find(peer => peer.id === snapshot.mediaBy);
  if (!snapshot.peers.some(peer => typeof peer.viewing === 'boolean'))
    return snapshot.mediaBy === snapshot.participantId ? null : sender ?? { name: 'Собеседник' };
  return sender && watching(sender) ? sender : others.find(watching) ?? null;
}

/** Tells the room once per change whether the film is open here. */
export class ViewingReport {
  constructor() { this.reset(); }
  reset() { this.sent = null; }
  /** Returns the value to send, or null. `viewing` must describe the snapshot's own epoch. */
  next(snapshot, viewing) {
    const known = snapshot.peers.find(peer => peer.id === snapshot.participantId)?.viewing;
    if (snapshot.status !== 'connected' || !snapshot.media || typeof known !== 'boolean') { this.sent = null; return null; }
    const key = `${snapshot.participantId}:${snapshot.epoch}`;
    if (viewing === (this.sent?.key === key ? this.sent.viewing : known)) return null;
    this.sent = { key, viewing };
    return viewing;
  }
}
