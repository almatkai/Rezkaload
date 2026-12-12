import { timeline } from '../core/watch-protocol.js';

export function startupPosition(watch, saved = 0, now = Date.now()) {
  if (watch?.bound && watch.state && watch.media)
    return Math.max(0, timeline(watch.state, now + (watch.clockOffset ?? 0)).position);
  return Number.isFinite(saved) ? Math.max(0, saved) : 0;
}
export function startupDuration(value) {
  return Number.isFinite(value) && value > 0 ? value : null;
}
export const startupText = phase => ({ search: 'Ищем видео…', check: 'Проверяем ссылку…', refresh: 'Обновляем ссылку…', buffer: 'Загрузка видео…' })[phase] ?? 'Загрузка видео…';
