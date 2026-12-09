// Browser-safe invitation parsing and human error text for «Смотреть вместе».
// Never echoes the raw input or protocol internals back to the user.
import { parseInvite, roomCode } from './watch-protocol.js';

export const INVITE_EXAMPLE = '100.64.1.2:47631 ABCD-EFGH-JKMN';
const WHOLE = `Нужна вся строка приглашения из Mac — адрес и код, например ${INVITE_EXAMPLE}`;
export const INVITE_ERRORS = Object.freeze({
  empty: 'Вставьте приглашение из Mac: «Смотреть вместе» → «Скопировать приглашение».',
  codeOnly: `Это только код комнаты. ${WHOLE}`,
  addressOnly: `Это только адрес. ${WHOLE}`,
  invalid: `Не удалось разобрать приглашение. ${WHOLE}`,
  lan: 'Адрес из локальной сети не подходит. Используйте приглашение с адресом Tailscale (100.x.y.z).',
});

export class InviteError extends Error {}

function isCode(value) {
  try { roomCode(value); return true; } catch { return false; }
}
function collapse(text) { return String(text ?? '').replace(/\s+/g, ' ').trim(); }
function isLan(value) {
  const host = value.replace(/^[a-z]+:\/\//i, '').split(/[/:]/)[0].split('.').map(Number);
  return host.length === 4 && host.every(n => Number.isInteger(n)) &&
    (host[0] === 10 || host[0] === 192 && host[1] === 168 || host[0] === 172 && host[1] >= 16 && host[1] <= 31);
}

/** Parses a full invitation (`host:port CODE`, either order). Throws InviteError with Russian text. */
export function readInvite(text) {
  const value = collapse(text);
  if (!value) throw new InviteError(INVITE_ERRORS.empty);
  if (value.length > 2200) throw new InviteError(INVITE_ERRORS.invalid);
  let parts = value.split(' ');
  if (parts.length === 1 && isCode(parts[0])) throw new InviteError(INVITE_ERRORS.codeOnly);
  if (parts.length === 2 && isCode(parts[0]) && !isCode(parts[1])) parts = [parts[1], parts[0]];
  if (parts.length > 2) throw new InviteError(INVITE_ERRORS.invalid);
  if (isLan(parts[0])) throw new InviteError(INVITE_ERRORS.lan);
  let invite;
  try { invite = parseInvite(parts.join(' ')); } catch { throw new InviteError(INVITE_ERRORS.invalid); }
  if (!invite.code) throw new InviteError(INVITE_ERRORS.addressOnly);
  return invite;
}

/** Recognises a complete invitation pasted into any field; null otherwise. */
export function detectInvite(text) {
  try { return readInvite(text); } catch { return null; }
}

export function formatCode(code) {
  return String(code ?? '').replace(/-/g, '').toUpperCase().match(/.{1,4}/g)?.join('-') ?? '';
}

/** Display form of an invitation: `host:port XXXX-XXXX-XXXX` (scheme/path dropped for ws://). */
export function formatInvite({ endpoint, code }) {
  const url = new URL(endpoint);
  const address = url.protocol === 'ws:' ? url.host : url.href;
  return `${address} ${formatCode(code)}`;
}

const TECHNICAL = /^(?:Error invoking remote method '[^']*':\s*)?(?:(?:Type|Range)?Error:\s*)?/u;
/** Strips Electron/IPC wrappers and replaces protocol-internal messages with user language. */
export function humanMessage(error, fallback = 'Не удалось выполнить действие') {
  let message = String(error?.message ?? error ?? '').replace(TECHNICAL, '').trim();
  message = message.replace(TECHNICAL, '').trim();
  if (!message) return fallback;
  if (/Некорректное сообщение комнаты/.test(message)) return 'Проверьте приглашение: адрес или код введены неверно.';
  if (/Недоверенный отправитель/.test(message)) return fallback;
  // Anything that is not Russian text is an internal/library message.
  if (!/[а-яё]/iu.test(message)) return fallback;
  return message;
}
