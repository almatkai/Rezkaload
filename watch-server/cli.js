import { createWatchServer } from './server.js';

const host = process.env.HOST ?? '127.0.0.1';
const port = Number(process.env.PORT ?? '8080');
const allowedOrigins = (process.env.ALLOWED_ORIGINS ?? '').split(',').map(value => value.trim()).filter(Boolean);
const app = createWatchServer({ host, port, allowedOrigins });
try {
  await app.listen();
  console.log('Watch server listening.');
} catch {
  console.error('Watch server failed to listen.');
  process.exitCode = 1;
}
for (const signal of ['SIGINT', 'SIGTERM']) {
  process.once(signal, () => { void app.close().catch(() => { process.exitCode = 1; }); });
}
