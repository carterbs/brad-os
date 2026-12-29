import { randomUUID } from 'node:crypto';
import type { NextFunction, Request, RequestHandler, Response } from 'express';
import { logger } from './logger.js';
import {
  instrumentHttpRequest,
  normalizeExpressRoute,
  resolveInternalTaskRoute,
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
export function createRequestLogger(): RequestHandler {
  return (req: Request, res: Response, next: NextFunction): void => {
    const requestId = requestIdFrom(req);
    const coldStart = firstApiRequest;
    firstApiRequest = false;

    const environment = /^\/api\/(dev|prod)(?:\/|\?|$)/.exec(req.originalUrl)?.[1];
    const apiEnvironment = environment === 'dev' || environment === 'prod' ? environment : undefined;
    const task = resolveInternalTaskRoute(req);
    const isTask = task.route !== undefined;
    res.setHeader('x-request-id', requestId);
    instrumentHttpRequest(req, res, next, {
      spanName: isTask ? 'internal.task' : 'http.server.request',
      eventName: isTask ? 'api.internal_task.completed' : 'api.request.completed',
      operation: 'request',
      source: 'api',
      resolveRoute: isTask ? () => task : (request) => ({
        route: normalizeExpressRoute(request),
        environment: apiEnvironment,
      }),
      onComplete: (info) => {
        const log = info.status >= 500 ? logger.error
          : info.status >= 400 ? logger.warn : logger.info;
        log('HTTP request completed', {
          requestId,
          environment: info.environment,
          method: req.method,
          route: info.route ?? 'unmatched',
          status: info.status,
          elapsedMs: Math.round(info.elapsedMs),
          outcome: info.outcome,
          errorCode: info.diagnostics?.code,
          validationIssues: info.diagnostics?.validationIssues,
          validationFields: info.diagnostics?.validationFields,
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
