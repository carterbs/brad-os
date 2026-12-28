import type { NextFunction, Request, RequestHandler, Response } from 'express';
import { getAuth } from 'firebase-admin/auth';

export interface HealthSyncOwnerContext {
  uid: string;
  legacyOwnerId: string | null;
}

export class HealthSyncAuthError extends Error {
  readonly code: string;
  readonly statusCode: number;

  constructor(code: string, message: string, statusCode: number) {
    super(message);
    this.name = 'HealthSyncAuthError';
    this.code = code;
    this.statusCode = statusCode;
  }
}

interface HealthSyncConfig {
  allowedUid: string;
  legacyOwnerId: string | null;
}

function readEnv(name: string): string | null {
  const value = process.env[name];
  if (typeof value !== 'string') return null;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : null;
}

export function getHealthSyncConfig(): HealthSyncConfig | null {
  const allowedUid = readEnv('HEALTH_SYNC_ALLOWED_UID');
  if (allowedUid === null) {
    return null;
  }
  const legacyUid = readEnv('HEALTH_SYNC_LEGACY_OWNER_UID');
  const legacyId = readEnv('HEALTH_SYNC_LEGACY_OWNER_ID') ?? 'default-user';
  const legacyOwnerId =
    legacyUid !== null && legacyUid === allowedUid ? legacyId : null;
  return { allowedUid, legacyOwnerId };
}

function isLoopbackHost(host: string | undefined): boolean {
  if (host === undefined || host === '') return false;
  return (
    host.startsWith('127.0.0.1:') ||
    host.startsWith('localhost:') ||
    host.startsWith('[::1]:')
  );
}

/**
 * Emulator-only verification seam for integration tests. It never activates in
 * production, without an explicit emulator loopback, or without an externally
 * supplied token.
 */
function readTestAuthToken(): string | null {
  if (process.env['NODE_ENV'] === 'production') return null;
  if (process.env['BRAD_LOCAL_DEV_ONLY'] !== 'true') return null;
  if (!isLoopbackHost(process.env['FIRESTORE_EMULATOR_HOST'])) return null;
  return readEnv('HEALTH_SYNC_TEST_AUTH_TOKEN');
}

function readBearerToken(req: Request): string | null {
  const header = req.headers.authorization;
  if (typeof header !== 'string') return null;
  const match = /^Bearer\s+(.+)$/i.exec(header.trim());
  if (match === null) return null;
  const token = match[1]?.trim() ?? '';
  return token.length > 0 ? token : null;
}

export function resolveHealthSyncOwnerFromToken(
  token: string,
  config: HealthSyncConfig
): Promise<HealthSyncOwnerContext> {
  const testToken = readTestAuthToken();
  if (testToken !== null && token === testToken) {
    return Promise.resolve({
      uid: config.allowedUid,
      legacyOwnerId: config.legacyOwnerId,
    });
  }
  return getAuth()
    .verifyIdToken(token)
    .then((verified) => {
    if (verified.uid !== config.allowedUid) {
      throw new HealthSyncAuthError(
        'ACCOUNT_NOT_ALLOWED',
        'This account is not allowed to use Health Sync',
        403
      );
    }
    return {
      uid: verified.uid,
      legacyOwnerId: config.legacyOwnerId,
    };
  });
}

export const requireHealthSyncOwner: RequestHandler = (
  req: Request,
  res: Response,
  next: NextFunction
): void => {
  const config = getHealthSyncConfig();
  if (config === null) {
    res.status(503).json({
      success: false,
      error: {
        code: 'HEALTH_SYNC_NOT_CONFIGURED',
        message:
          'Apple Health history sync is not configured on this server. Legacy sync remains available.',
      },
    });
    return;
  }

  const token = readBearerToken(req);
  if (token === null) {
    res.status(401).json({
      success: false,
      error: {
        code: 'AUTH_REQUIRED',
        message: 'A verified account token is required',
      },
    });
    return;
  }

  resolveHealthSyncOwnerFromToken(token, config)
    .then((owner) => {
      res.locals['healthSyncOwner'] = owner;
      next();
    })
    .catch((error: unknown) => {
      if (error instanceof HealthSyncAuthError) {
        res.status(error.statusCode).json({
          success: false,
          error: { code: error.code, message: error.message },
        });
        return;
      }
      res.status(401).json({
        success: false,
        error: {
          code: 'AUTH_INVALID',
          message: 'Invalid account token',
        },
      });
    });
};

export function getHealthSyncOwner(res: Response): HealthSyncOwnerContext {
  const owner = res.locals['healthSyncOwner'] as HealthSyncOwnerContext | undefined;
  if (owner === undefined) {
    throw new Error('Health sync owner context is unavailable');
  }
  return owner;
}
