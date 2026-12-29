import { logger } from '../logger.js';
import type {
  TelemetryQueueConfig,
  TelemetrySignal,
} from '../../types/telemetry.js';

export const DEFAULT_TELEMETRY_QUEUE_CONFIG: TelemetryQueueConfig = {
  maxItems: 256,
  maxBytes: 2 * 1024 * 1024,
  ttlMs: 30_000,
  maxAttempts: 4,
  requestTimeoutMs: 2_000,
  backoffBaseMs: 500,
  maxBackoffMs: 10_000,
};

export type TelemetryHeaderProvider = () => Promise<Record<string, string>>;

export interface BoundedOtlpExporterOptions {
  collectorUrl: string;
  getHeaders: TelemetryHeaderProvider;
  queue?: Partial<TelemetryQueueConfig>;
  fetchImpl?: typeof fetch;
  now?: () => number;
}

export interface TelemetryExporterStats {
  enqueued: number;
  exported: number;
  exportFailures: number;
  queueDrops: number;
  queuedItems: number;
  queuedBytes: number;
  lastFailureReason: string | undefined;
}

interface QueuedPayload {
  signal: TelemetrySignal;
  body: Uint8Array;
  bytes: number;
  enqueuedAt: number;
  attempts: number;
  nextAttemptAt: number;
}

type AttemptResult =
  | { ok: true }
  | { ok: false; retryable: boolean; reason: string; retryAfterMs?: number };

const signalPaths: Record<TelemetrySignal, string> = {
  traces: '/v1/traces',
  logs: '/v1/logs',
  metrics: '/v1/metrics',
};

function statusIsRetryable(status: number): boolean {
  return status === 408 || status === 429 || status >= 500;
}

export class BoundedOtlpExporter {
  private readonly queueConfig: TelemetryQueueConfig;
  private readonly endpointBase: string;
  private readonly getHeaders: TelemetryHeaderProvider;
  private readonly fetchImpl: typeof fetch;
  private readonly now: () => number;
  private readonly queue: QueuedPayload[] = [];
  private timer: NodeJS.Timeout | undefined;
  private draining = false;
  private closed = false;
  private queuedBytes = 0;
  private enqueued = 0;
  private exported = 0;
  private exportFailures = 0;
  private queueDrops = 0;
  private lastFailureReason: string | undefined;

  constructor(options: BoundedOtlpExporterOptions) {
    this.queueConfig = {
      ...DEFAULT_TELEMETRY_QUEUE_CONFIG,
      ...options.queue,
    };
    this.endpointBase = options.collectorUrl.replace(/\/+$/, '');
    this.getHeaders = options.getHeaders;
    this.fetchImpl = options.fetchImpl ?? fetch;
    this.now = options.now ?? Date.now;
  }

  getStats(): TelemetryExporterStats {
    return {
      enqueued: this.enqueued,
      exported: this.exported,
      exportFailures: this.exportFailures,
      queueDrops: this.queueDrops,
      queuedItems: this.queue.length,
      queuedBytes: this.queuedBytes,
      lastFailureReason: this.lastFailureReason,
    };
  }

  enqueue(signal: TelemetrySignal, payload: string | Uint8Array): boolean {
    if (this.closed) return false;
    const body = typeof payload === 'string' ? new TextEncoder().encode(payload) : payload;
    const bytes = body.byteLength;
    if (bytes === 0 || bytes > this.queueConfig.maxBytes) {
      this.recordDrop(signal, 'invalid_payload');
      return false;
    }
    const now = this.now();
    this.dropExpired(now);
    while (
      this.queue.length >= this.queueConfig.maxItems ||
      this.queuedBytes + bytes > this.queueConfig.maxBytes
    ) {
      const dropped = this.queue.shift();
      if (dropped === undefined) break;
      this.queuedBytes -= dropped.bytes;
      this.recordDrop(dropped.signal, 'queue_full');
    }
    this.queue.push({
      signal,
      body,
      bytes,
      enqueuedAt: now,
      attempts: 0,
      nextAttemptAt: now,
    });
    this.queuedBytes += bytes;
    this.enqueued += 1;
    this.schedule();
    return true;
  }

  async flush(timeoutMs: number): Promise<void> {
    const deadline = this.now() + Math.max(0, timeoutMs);
    await this.drain(deadline, true);
    this.schedule();
  }

  async shutdown(timeoutMs: number): Promise<void> {
    if (this.closed) return;
    await this.flush(timeoutMs);
    this.closed = true;
    this.clearTimer();
    while (this.queue.length > 0) {
      const dropped = this.queue.shift();
      if (dropped === undefined) break;
      this.queuedBytes -= dropped.bytes;
      this.recordDrop(dropped.signal, 'expired');
    }
  }

  private dropExpired(now: number): void {
    while (this.queue.length > 0) {
      const first = this.queue[0];
      if (first === undefined || now - first.enqueuedAt < this.queueConfig.ttlMs) {
        return;
      }
      this.queue.shift();
      this.queuedBytes -= first.bytes;
      this.recordDrop(first.signal, 'expired');
    }
  }

  private recordDrop(signal: TelemetrySignal, reason: string): void {
    this.queueDrops += 1;
    this.lastFailureReason = reason;
    logger.warn('Telemetry queue dropped', {
      event: 'telemetry_queue_dropped',
      signal,
      reason,
      queueDrops: this.queueDrops,
    });
  }

  private recordFailure(
    signal: TelemetrySignal,
    reason: string,
    attempts: number
  ): void {
    this.exportFailures += 1;
    this.lastFailureReason = reason;
    logger.warn('Telemetry export failed', {
      event: 'telemetry_export_failed',
      signal,
      reason,
      attempts,
      exportFailures: this.exportFailures,
    });
  }

  private clearTimer(): void {
    if (this.timer !== undefined) {
      clearTimeout(this.timer);
      this.timer = undefined;
    }
  }

  private schedule(): void {
    if (this.closed || this.draining || this.queue.length === 0) return;
    const first = this.queue[0];
    if (first === undefined) return;
    const delay = Math.max(0, first.nextAttemptAt - this.now());
    this.clearTimer();
    this.timer = setTimeout(() => {
      this.timer = undefined;
      void this.drain(this.now() + this.queueConfig.requestTimeoutMs, false);
    }, delay);
    this.timer.unref();
  }

  private async drain(deadline: number, ignoreBackoff: boolean): Promise<void> {
    if (this.draining) return;
    if (this.closed) return;
    this.draining = true;
    try {
      while (this.queue.length > 0 && this.now() < deadline) {
        const item = this.queue[0];
        if (item === undefined) break;
        const now = this.now();
        if (now - item.enqueuedAt >= this.queueConfig.ttlMs) {
          this.queue.shift();
          this.queuedBytes -= item.bytes;
          this.recordDrop(item.signal, 'expired');
          continue;
        }
        if (!ignoreBackoff && now < item.nextAttemptAt) break;
        this.queue.shift();
        this.queuedBytes -= item.bytes;

        const result = await this.send(item);
        if (result.ok) {
          this.exported += 1;
          continue;
        }

        const nextAttempt = item.attempts + 1;
        this.recordFailure(item.signal, result.reason, nextAttempt);
        const remaining = deadline - this.now();
        if (
          result.retryable &&
          nextAttempt < this.queueConfig.maxAttempts &&
          remaining > 0
        ) {
          const backoff = Math.min(
            this.queueConfig.maxBackoffMs,
            this.queueConfig.backoffBaseMs * 2 ** (nextAttempt - 1)
          );
          this.queue.unshift({
            ...item,
            attempts: nextAttempt,
            nextAttemptAt:
              this.now() + Math.max(backoff, result.retryAfterMs ?? 0),
          });
          this.queuedBytes += item.bytes;
          break;
        }
        this.recordDrop(item.signal, result.reason);
      }
    } finally {
      this.draining = false;
      if (!this.closed && this.queue.length > 0) {
        const next = this.queue[0];
        if (next !== undefined && next.nextAttemptAt <= this.now()) {
          const delay = ignoreBackoff ? 0 : this.queueConfig.backoffBaseMs;
          this.timer = setTimeout(() => {
            this.timer = undefined;
            void this.drain(
              this.now() + this.queueConfig.requestTimeoutMs,
              false
            );
          }, delay);
          this.timer.unref();
        } else {
          this.schedule();
        }
      }
    }
  }

  private async send(item: QueuedPayload): Promise<AttemptResult> {
    try {
      const authHeaders = await this.getHeaders();
      const response = await this.fetchImpl(
        `${this.endpointBase}${signalPaths[item.signal]}`,
        {
          method: 'POST',
          headers: {
            'content-type': 'application/json',
            ...authHeaders,
          },
          body: Buffer.from(item.body),
          signal: AbortSignal.timeout(this.queueConfig.requestTimeoutMs),
        }
      );
      if (response.ok) return { ok: true };
      await response.body?.cancel().catch(() => undefined);
      const retryAfter = response.headers.get('retry-after');
      const retryAfterSeconds =
        retryAfter !== null && /^\d{1,3}$/.test(retryAfter)
          ? Number.parseInt(retryAfter, 10)
          : 0;
      return {
        ok: false,
        retryable: statusIsRetryable(response.status),
        reason: response.status >= 500 ? 'http_5xx' : 'http_4xx',
        retryAfterMs:
          retryAfterSeconds > 0
            ? Math.min(30_000, retryAfterSeconds * 1_000)
            : undefined,
      };
    } catch (error) {
      const name = error instanceof Error ? error.name : 'UnknownError';
      return {
        ok: false,
        retryable: true,
        reason: name === 'TimeoutError' || name === 'AbortError' ? 'timeout' : 'network',
      };
    }
  }
}
