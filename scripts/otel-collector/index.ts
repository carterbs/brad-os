import { startCollectorFromEnv } from './collector.js';

void startCollectorFromEnv(process.env).catch((error: unknown) => {
  const message = error instanceof Error ? error.message : 'Unknown startup error';
  console.error(`[otel-collector] ${message}`);
  process.exitCode = 1;
});
