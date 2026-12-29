import { context, isSpanContextValid, trace } from '@opentelemetry/api';

type LogMetadata = Record<string, unknown>;

interface StructuredLogger {
  info(message: string, metadata?: LogMetadata): void;
  warn(message: string, metadata?: LogMetadata): void;
  error(message: string, metadata?: LogMetadata): void;
}

function writeLog(
  severity: 'ERROR' | 'INFO' | 'WARNING',
  message: string,
  metadata: LogMetadata = {}
): void {
  const spanContext = trace.getSpan(context.active())?.spanContext();
  const traceContext =
    spanContext !== undefined && isSpanContextValid(spanContext)
      ? { traceId: spanContext.traceId, spanId: spanContext.spanId }
      : {};
  const record = JSON.stringify({
    ...traceContext,
    ...metadata,
    severity,
    message,
  });

  if (severity === 'ERROR') {
    console.error(record);
    return;
  }
  if (severity === 'WARNING') {
    console.warn(record);
    return;
  }
  console.info(record);
}

export function logInfo(message: string, metadata?: LogMetadata): void {
  writeLog('INFO', message, metadata);
}

export function logWarning(message: string, metadata?: LogMetadata): void {
  writeLog('WARNING', message, metadata);
}

export function logError(message: string, metadata?: LogMetadata): void {
  writeLog('ERROR', message, metadata);
}

export const logger: StructuredLogger = {
  info: logInfo,
  warn: logWarning,
  error: logError,
};
