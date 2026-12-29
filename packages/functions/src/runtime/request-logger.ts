import { randomUUID } from 'node:crypto';
import type { NextFunction, Request, RequestHandler, Response } from 'express';
import { logger } from './logger.js';
import type { ApiEnvironment } from './environment-context.js';
import {
  instrumentHttpRequest,
  normalizeExpressRoute,
} from './telemetry/request.js';

let firstApiRequest = true;

function requestIdFrom(request: Request): string {
  const supplied = request.get('x-request-id');
  if (
    supplied !== undefined &&
    supplied.length > 0 &&
    supplied.length <= 128 &&
    /^[\w.:/-]+$/.test(supplied)
  ) {
    return supplied;
  }
  return randomUUID();
}

/**
 * Emit one body-free structured record and one correlated server span when an
 * API response completes. Concrete paths and queries never enter telemetry.
 */
export function createRequestLogger(
  environment: ApiEnvironment
): RequestHandler {
  return (req: Request, res: Response, next: NextFunction): void => {
    const requestId = requestIdFrom(req);
    const coldStart = firstApiRequest;
    firstApiRequest = false;

    res.setHeader('x-request-id', requestId);
    instrumentHttpRequest(req, res, next, {
      spanName: 'http.server.request',
      eventName: 'api.request.completed',
      environment,
      operation: 'request',
      source: 'api',
      resolveRoute: (request) => ({
        route: normalizeExpressRoute(request),
        environment,
      }),
      onComplete: (info) => {
        logger.info('HTTP request completed', {
          requestId,
          environment: info.environment ?? environment,
          method: req.method,
          route: info.route ?? 'unmatched',
          status: info.status,
          elapsedMs: Math.round(info.elapsedMs),
          revision: process.env['K_REVISION'],
          coldStart,
          traceId: info.traceId,
          spanId: info.spanId,
        });
      },
    });
  };
}

export function resetRequestLoggerForTests(): void {
  firstApiRequest = true;
}
