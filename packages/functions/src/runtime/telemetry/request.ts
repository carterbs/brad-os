import type { NextFunction, Request, Response } from 'express';
import {
  TELEMETRY_HTTP_METHODS,
  type TelemetryApiEnvironment,
  type TelemetryAttributes,
  type TelemetryErrorCategory,
  type TelemetryEventName,
  type TelemetryOperation,
  type TelemetryOutcome,
  type TelemetrySpanName,
} from '../../types/telemetry.js';
import {
  isAllowedHttpRoute,
  normalizeHttpRoute,
  parseVettedTraceContext,
} from './contract.js';
import {
  getActiveTelemetry,
  withTelemetrySpanContext,
} from './runtime.js';
import { summarizeHttpError, type HttpErrorDiagnostics } from './http-error.js';

export interface HttpTelemetryCompletion {
  status: number;
  elapsedMs: number;
  route: string | undefined;
  environment: TelemetryApiEnvironment | undefined;
  outcome: TelemetryOutcome;
  errorCategory: TelemetryErrorCategory | undefined;
  diagnostics: HttpErrorDiagnostics | undefined;
  traceId: string | undefined;
  spanId: string | undefined;
  aborted: boolean;
}

export interface HttpTelemetryOptions {
  spanName: TelemetrySpanName;
  eventName: TelemetryEventName;
  environment?: TelemetryApiEnvironment;
  resolveRoute?: (request: Request) => {
    route: string | undefined;
    environment?: TelemetryApiEnvironment;
  };
  operation?: TelemetryOperation;
  source?: TelemetryAttributes['brados.source'];
  onComplete?: (info: HttpTelemetryCompletion) => void;
}

function normalizedMethod(request: Request): TelemetryAttributes['http.request.method'] | undefined {
  const method = request.method.toUpperCase();
  return (TELEMETRY_HTTP_METHODS as readonly string[]).includes(method)
    ? (method as TelemetryAttributes['http.request.method'])
    : undefined;
}

export function normalizeExpressRoute(request: Request): string | undefined {
  const routePath = request.route?.path;
  if (typeof routePath !== 'string') {
    return normalizeHttpRoute(request.originalUrl);
  }
  const base = request.baseUrl.replace(/\/+$/, '');
  const raw = routePath === '/'
    ? base
    : `${base}${routePath.startsWith('/') ? routePath : `/${routePath}`}`;
  const normalized = raw.replace(/:([A-Za-z][A-Za-z0-9]*)/g, '{$1}').replace(/\/+$/, '');
  return isAllowedHttpRoute(normalized) ? normalized : undefined;
}

export function resolveInternalTaskRoute(
  request: Request
): { route: string | undefined; environment: TelemetryApiEnvironment | undefined } {
  const path = request.originalUrl.split(/[?#]/, 1)[0] ?? '';
  const match = /^\/internal\/tasks\/(dev|prod)\/(strava-activity|training-reconcile)$/.exec(path);
  if (match === null) return { route: undefined, environment: undefined };
  const environment = match[1] as TelemetryApiEnvironment;
  const task = match[2];
  return {
    route: `/internal/tasks/{environment}/${task ?? 'unknown'}`,
    environment,
  };
}

export function instrumentHttpRequest(
  request: Request,
  response: Response,
  next: NextFunction,
  options: HttpTelemetryOptions
): void {
  const startedAt = performance.now();
  const initial = options.resolveRoute?.(request) ?? {
    route: undefined,
    environment: options.environment,
  };
  const initialEnvironment = initial.environment ?? options.environment;
  const initialRoute =
    initial.route !== undefined && isAllowedHttpRoute(initial.route)
      ? initial.route
      : undefined;
  const method = normalizedMethod(request);
  const traceContext = parseVettedTraceContext(
    request.headers['traceparent'],
    request.headers['tracestate']
  );
  const initialAttributes: TelemetryAttributes = {
    ...(method !== undefined ? { 'http.request.method': method } : {}),
    ...(initialRoute !== undefined ? { 'http.route': initialRoute } : {}),
    ...(initialEnvironment !== undefined
      ? { 'brados.api.environment': initialEnvironment }
      : {}),
    ...(options.operation !== undefined
      ? { 'brados.operation': options.operation }
      : {}),
    ...(options.source !== undefined ? { 'brados.source': options.source } : {}),
  };

  withTelemetrySpanContext(
    {
      name: options.spanName,
      kind: 'server',
      attributes: initialAttributes,
      ...(traceContext !== undefined
        ? {
            traceparent: traceContext.traceparent,
            tracestate: traceContext.traceState,
          }
        : {}),
    },
    (span, activeTraceContext) => {
      let diagnostics: HttpErrorDiagnostics | undefined;
      const sendJson = response.json.bind(response);
      response.json = (body?: unknown): Response => {
        if (response.statusCode >= 400) diagnostics = summarizeHttpError(body);
        return sendJson(body);
      };

      let completed = false;
      const complete = (aborted: boolean): void => {
        if (completed) return;
        completed = true;
        const elapsedMs = Math.max(0, performance.now() - startedAt);
        const status = aborted && !response.writableEnded ? 499 : response.statusCode;
        const outcome: TelemetryOutcome =
          aborted && !response.writableEnded
            ? 'cancelled'
            : status >= 400
              ? 'error'
              : 'success';
        const errorCategory: TelemetryErrorCategory | undefined =
          outcome === 'error'
            ? status >= 500
              ? 'http_5xx'
              : 'http_4xx'
            : undefined;
        const resolved = options.resolveRoute?.(request);
        const route =
          resolved?.route !== undefined && isAllowedHttpRoute(resolved.route)
            ? resolved.route
            : initialRoute;
        const environment = resolved?.environment ?? initialEnvironment;
        const attributes: TelemetryAttributes = {
          ...(method !== undefined ? { 'http.request.method': method } : {}),
          ...(route !== undefined ? { 'http.route': route } : {}),
          ...(environment !== undefined
            ? { 'brados.api.environment': environment }
            : {}),
          'http.response.status_code': status,
          'brados.outcome': outcome,
          ...(errorCategory !== undefined ? { 'error.type': errorCategory } : {}),
          ...(options.operation !== undefined
            ? { 'brados.operation': options.operation }
            : {}),
          ...(options.source !== undefined
            ? { 'brados.source': options.source }
            : {}),
        };
        span.setAttribute('http.response.status_code', status);
        span.setOutcome(outcome, errorCategory);
        const telemetry = getActiveTelemetry();
        const correlation = activeTraceContext;
        const failure = outcome === 'error'
          ? diagnostics ?? { code: 'UNCLASSIFIED' as const }
          : undefined;
        if (failure !== undefined) span.setAttribute('brados.api.error_code', failure.code);
        telemetry.recordEvent(options.eventName, {
          ...attributes,
          'brados.api.duration_ms': Math.round(elapsedMs),
          'brados.api.error_code': failure?.code,
          'brados.api.validation_issues': failure?.validationIssues,
          'brados.api.validation_fields': failure?.validationFields,
        }, correlation);
        telemetry.count('brad.api.requests', 1, attributes);
        telemetry.recordDuration(
          'brad.api.request.duration',
          elapsedMs,
          attributes
        );
        if (outcome === 'error') {
          telemetry.count('brad.api.errors', 1, attributes);
        }
        options.onComplete?.({
          status,
          elapsedMs,
          route,
          environment,
          outcome,
          errorCategory,
          diagnostics: failure,
          traceId: correlation?.traceId,
          spanId: correlation?.spanId,
          aborted,
        });
        span.end();
      };
      response.once('finish', () => complete(false));
      response.once('close', () => complete(!response.writableEnded));
      next();
    }
  );
}
