import { afterEach, describe, expect, it, vi } from 'vitest';

vi.mock('../logger.js', () => ({
  logger: {
    info: vi.fn(),
    warn: vi.fn(),
    error: vi.fn(),
  },
}));

import { logger } from '../logger.js';
import { BoundedOtlpExporter } from './exporter.js';

const okResponse = (): Response =>
  new Response(null, { status: 200 });

describe('bounded OTLP exporter', () => {
  afterEach(() => {
    vi.clearAllMocks();
  });

  it('drops the oldest item and reports queue-full drops separately', async () => {
    const fetchImpl = vi.fn(async () => okResponse());
    const exporter = new BoundedOtlpExporter({
      collectorUrl: 'http://127.0.0.1:4318',
      getHeaders: async () => ({}),
      fetchImpl,
      queue: { maxItems: 2, maxBytes: 1024, ttlMs: 60_000 },
    });

    exporter.enqueue('traces', '{"resourceSpans":[]}');
    exporter.enqueue('logs', '{"resourceLogs":[]}');
    exporter.enqueue('metrics', '{"resourceMetrics":[]}');

    expect(exporter.getStats()).toMatchObject({
      queuedItems: 2,
      queueDrops: 1,
      exportFailures: 0,
    });
    expect(logger.warn).toHaveBeenCalledWith(
      'Telemetry queue dropped',
      expect.objectContaining({
        event: 'telemetry_queue_dropped',
        signal: 'traces',
        reason: 'queue_full',
      })
    );
    await exporter.shutdown(100);
  });

  it('expires stale queued batches instead of replaying them later', async () => {
    let now = 1_000;
    const fetchImpl = vi.fn(async () => okResponse());
    const exporter = new BoundedOtlpExporter({
      collectorUrl: 'http://127.0.0.1:4318',
      getHeaders: async () => ({}),
      fetchImpl,
      now: () => now,
      queue: { ttlMs: 50, maxItems: 8, maxBytes: 1024 },
    });
    exporter.enqueue('traces', '{"resourceSpans":[]}');
    now += 51;
    exporter.enqueue('logs', '{"resourceLogs":[]}');

    expect(exporter.getStats()).toMatchObject({
      queuedItems: 1,
      queueDrops: 1,
    });
    expect(logger.warn).toHaveBeenCalledWith(
      'Telemetry queue dropped',
      expect.objectContaining({ reason: 'expired', signal: 'traces' })
    );
    await exporter.shutdown(100);
  });

  it('retries a transient failure and then exports the same payload', async () => {
    const fetchImpl = vi
      .fn<typeof fetch>()
      .mockResolvedValueOnce(new Response(null, { status: 503 }))
      .mockResolvedValueOnce(okResponse());
    const exporter = new BoundedOtlpExporter({
      collectorUrl: 'https://collector.example.test',
      getHeaders: async () => ({ Authorization: 'Bearer synthetic-id-token' }),
      fetchImpl,
      queue: { backoffBaseMs: 1, maxAttempts: 3, requestTimeoutMs: 100 },
    });
    exporter.enqueue('traces', '{"resourceSpans":[]}');
    await new Promise((resolve) => setTimeout(resolve, 15));
    await exporter.flush(200);

    expect(fetchImpl).toHaveBeenCalledTimes(2);
    expect(fetchImpl.mock.calls[0]?.[0]).toBe(
      'https://collector.example.test/v1/traces'
    );
    expect(exporter.getStats()).toMatchObject({
      exported: 1,
      exportFailures: 1,
      queueDrops: 0,
    });
    const requestInit = fetchImpl.mock.calls[0]?.[1];
    expect(requestInit?.method).toBe('POST');
    expect(requestInit?.headers).toMatchObject({
      'content-type': 'application/json',
      Authorization: 'Bearer synthetic-id-token',
    });
    await exporter.shutdown(100);
  });

  it('keeps failures and queue drops distinct during an outage', async () => {
    const fetchImpl = vi.fn<typeof fetch>().mockRejectedValue(new Error('offline'));
    const exporter = new BoundedOtlpExporter({
      collectorUrl: 'https://collector.example.test',
      getHeaders: async () => {
        throw new Error('metadata unavailable');
      },
      fetchImpl,
      queue: { maxAttempts: 1, requestTimeoutMs: 50 },
    });
    exporter.enqueue('logs', '{"resourceLogs":[]}');
    await exporter.flush(100);

    const stats = exporter.getStats();
    expect(stats.exportFailures).toBeGreaterThan(0);
    expect(stats.queueDrops).toBeGreaterThan(0);
    const warningCalls = vi.mocked(logger.warn).mock.calls;
    expect(warningCalls.some(([, metadata]) =>
      (metadata as { event?: string }).event === 'telemetry_export_failed'
    )).toBe(true);
    expect(warningCalls.some(([, metadata]) =>
      (metadata as { event?: string }).event === 'telemetry_queue_dropped'
    )).toBe(true);
    await exporter.shutdown(100);
  });
});
