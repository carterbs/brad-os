import express, {
  type NextFunction,
  type Request,
  type RequestHandler,
  type Response,
  type Router,
} from 'express';
import {
  TELEMETRY_CLIENT_SURFACES,
  type TelemetryClientSurface,
  type TelemetryRuntimeConfig,
  type TelemetryService,
  type TelemetrySignal,
} from '../types/telemetry.js';
import type { ApiEnvironment } from '../runtime/environment-context.js';
import {
  isAppCheckBypassEnabled,
  verifyAppCheckToken,
} from '../middleware/app-check.js';
import { logger } from '../runtime/logger.js';
import {
  TelemetryPayloadError,
  forwardSanitizedOtlp,
  sanitizeOtlpPayload,
} from '../runtime/telemetry/index.js';
import {
  TELEMETRY_MAX_BODY_BYTES,
} from '../schemas/telemetry.schema.js';

interface SurfaceDefinition {
  service: TelemetryService;
  requiresIosIdentity: boolean;
}

const surfaceDefinitions: Record<TelemetryClientSurface, SurfaceDefinition> = {
  ios: { service: 'brad-os-ios', requiresIosIdentity: true },
  watch: { service: 'brad-os-watch', requiresIosIdentity: true },
  cli: { service: 'brad-os-cli', requiresIosIdentity: false },
};

const signalDefinitions: { signal: TelemetrySignal; path: string }[] = [
  { signal: 'traces', path: 'traces' },
  { signal: 'logs', path: 'logs' },
  { signal: 'metrics', path: 'metrics' },
];

function sendError(
  res: Response,
  status: number,
  code: string,
  message: string
): void {
  res.status(status).json({
    success: false,
    error: { code, message },
  });
}

function authenticateTelemetryRequest(
  surface: TelemetryClientSurface,
  config: TelemetryRuntimeConfig
): RequestHandler {
  const definition = surfaceDefinitions[surface];
  return (req: Request, res: Response, next: NextFunction): void => {
    if (!config.enabled || !config.intakeEnabled) {
      sendError(res, 404, 'NOT_FOUND', 'Route not found');
      return;
    }
    if (isAppCheckBypassEnabled()) {
      next();
      return;
    }
    const appCheckToken = req.headers['x-firebase-appcheck'];
    if (typeof appCheckToken !== 'string' || appCheckToken === '') {
      sendError(res, 401, 'APP_CHECK_MISSING', 'Missing App Check token');
      return;
    }
    void verifyAppCheckToken(appCheckToken)
      .then((verified) => {
        if (definition.requiresIosIdentity) {
          if (config.iosAppId === undefined) {
            sendError(
              res,
              503,
              'TELEMETRY_IDENTITY_UNAVAILABLE',
              'Telemetry identity is not configured'
            );
            return;
          }
          if (verified.appId !== config.iosAppId) {
            logger.warn('Telemetry intake authentication rejected', {
              event: 'api.telemetry_intake.rejected',
              reason: 'app_identity_mismatch',
              surface,
            });
            sendError(
              res,
              403,
              'APP_IDENTITY_MISMATCH',
              'App identity is not permitted for telemetry intake'
            );
            return;
          }
        }
        next();
      })
      .catch(() => {
        logger.warn('Telemetry intake authentication failed', {
          event: 'api.telemetry_intake.rejected',
          reason: 'app_check_invalid',
          surface,
        });
        sendError(res, 401, 'APP_CHECK_INVALID', 'Invalid App Check token');
      });
  };
}

function createIntakeHandler(
  environment: ApiEnvironment,
  surface: TelemetryClientSurface,
  signal: TelemetrySignal,
  config: TelemetryRuntimeConfig
): RequestHandler {
  const definition = surfaceDefinitions[surface];
  return (req: Request, res: Response): void => {
    try {
      const sanitized = sanitizeOtlpPayload(signal, req.body, {
        mode: 'hosted',
        expectedService: definition.service,
        apiEnvironment: environment,
        defaultDeploymentEnvironment: config.deploymentEnvironment,
      });
      const accepted = forwardSanitizedOtlp(signal, sanitized.payload);
      if (!accepted) {
        res.setHeader('Retry-After', '1');
        sendError(
          res,
          503,
          'TELEMETRY_UNAVAILABLE',
          'Telemetry intake is temporarily unavailable'
        );
        return;
      }
      res.status(200).json({ partialSuccess: {} });
    } catch (error) {
      if (error instanceof TelemetryPayloadError) {
        logger.warn('Telemetry intake rejected', {
          event: 'api.telemetry_intake.rejected',
          reason: error.reason,
          signal,
          surface,
          environment,
        });
        sendError(
          res,
          400,
          'TELEMETRY_PAYLOAD_INVALID',
          'Telemetry payload is not allowed'
        );
        return;
      }
      logger.error('Telemetry intake failed', {
        event: 'api.telemetry_intake.rejected',
        reason: 'internal_error',
        signal,
        surface,
        environment,
      });
      sendError(
        res,
        500,
        'INTERNAL_ERROR',
        'An unexpected error occurred'
      );
    }
  };
}

function telemetryBodyErrorHandler(
  error: unknown,
  _req: Request,
  res: Response,
  _next: NextFunction
): void {
  const type =
    typeof error === 'object' && error !== null && 'type' in error
      ? (error as { type?: unknown }).type
      : undefined;
  if (type === 'entity.too.large') {
    sendError(
      res,
      413,
      'TELEMETRY_PAYLOAD_TOO_LARGE',
      'Telemetry payload exceeds the allowed size'
    );
    return;
  }
  sendError(
    res,
    400,
    'TELEMETRY_PAYLOAD_INVALID',
    'Telemetry payload is invalid'
  );
}

export function createTelemetryRouter(
  environment: ApiEnvironment,
  config: TelemetryRuntimeConfig
): Router {
  const router = express.Router({ strict: true });
  for (const surface of TELEMETRY_CLIENT_SURFACES) {
    const authenticate = authenticateTelemetryRequest(surface, config);
    for (const { signal, path } of signalDefinitions) {
      router.post(
        `/${surface}/v1/${path}`,
        authenticate,
        express.json({
          limit: TELEMETRY_MAX_BODY_BYTES,
          type: 'application/json',
          strict: true,
        }),
        createIntakeHandler(environment, surface, signal, config)
      );
    }
  }
  router.use(telemetryBodyErrorHandler);
  return router;
}
