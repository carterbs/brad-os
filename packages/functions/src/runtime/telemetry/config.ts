import {
  TELEMETRY_DEPLOYMENT_ENVIRONMENTS,
  type TelemetryApiEnvironment,
  type TelemetryDeploymentEnvironment,
  type TelemetryRuntimeConfig,
} from '../../types/telemetry.js';

const appIdPattern = /^[A-Za-z0-9:._-]{1,128}$/;
const versionPattern = /^[A-Za-z0-9._@:+-]{1,64}$/;
const loopbackHosts = new Set(['127.0.0.1', 'localhost', '::1', '[::1]']);

export class TelemetryConfigError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'TelemetryConfigError';
  }
}

function parseBoolean(value: string | undefined, name: string): boolean {
  if (value === undefined || value === '') return false;
  if (value === 'true') return true;
  if (value === 'false') return false;
  throw new TelemetryConfigError(`${name} must be true or false`);
}

function parseUrl(value: string, name: string): URL {
  let parsed: URL;
  try {
    parsed = new URL(value);
  } catch {
    throw new TelemetryConfigError(`${name} must be a valid URL`);
  }
  if (parsed.username !== '' || parsed.password !== '') {
    throw new TelemetryConfigError(`${name} must not contain credentials`);
  }
  if (parsed.search !== '' || parsed.hash !== '') {
    throw new TelemetryConfigError(`${name} must not contain a query or fragment`);
  }
  if (parsed.pathname !== '/' && parsed.pathname !== '') {
    throw new TelemetryConfigError(`${name} must not contain a path`);
  }
  return parsed;
}

function validateCollectorUrl(
  value: string,
  auth: 'google_id_token' | 'none'
): URL {
  const parsed = parseUrl(value, 'BRAD_TELEMETRY_COLLECTOR_URL');
  if (auth === 'google_id_token') {
    if (parsed.protocol !== 'https:') {
      throw new TelemetryConfigError(
        'BRAD_TELEMETRY_COLLECTOR_URL must use HTTPS with google_id_token authentication'
      );
    }
    return parsed;
  }
  if (!loopbackHosts.has(parsed.hostname)) {
    throw new TelemetryConfigError(
      'BRAD_TELEMETRY_COLLECTOR_AUTH=none is only allowed for a loopback collector'
    );
  }
  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
    throw new TelemetryConfigError('Loopback collector must use HTTP or HTTPS');
  }
  return parsed;
}

function parseDeploymentEnvironment(
  raw: string | undefined,
  nodeEnvironment: string | undefined
): TelemetryDeploymentEnvironment {
  if (raw !== undefined && raw !== '') {
    if (!(TELEMETRY_DEPLOYMENT_ENVIRONMENTS as readonly string[]).includes(raw)) {
      throw new TelemetryConfigError(
        'BRAD_TELEMETRY_DEPLOYMENT_ENVIRONMENT must be production, development, or qa'
      );
    }
    return raw as TelemetryDeploymentEnvironment;
  }
  return nodeEnvironment === 'production' ? 'production' : 'development';
}

function parseVersion(value: string | undefined): string {
  if (value === undefined || value === '') return 'unknown';
  if (!versionPattern.test(value)) {
    throw new TelemetryConfigError('BRAD_TELEMETRY_SERVICE_VERSION is invalid');
  }
  return value;
}

function parseApiEnvironment(
  value: string | undefined
): TelemetryApiEnvironment | undefined {
  if (value === undefined || value === '') return undefined;
  if (value !== 'dev' && value !== 'prod') {
    throw new TelemetryConfigError('BRAD_TELEMETRY_API_ENVIRONMENT must be dev or prod');
  }
  return value;
}

function disabledConfig(
  nodeEnvironment: string | undefined
): TelemetryRuntimeConfig {
  return {
    enabled: false,
    intakeEnabled: false,
    collectorUrl: undefined,
    collectorAudience: undefined,
    collectorAuth: 'google_id_token',
    deploymentEnvironment:
      nodeEnvironment === 'production' ? 'production' : 'development',
    serviceVersion: 'unknown',
    apiEnvironment: undefined,
    iosAppId: undefined,
  };
}

export function readTelemetryConfig(
  environment: NodeJS.ProcessEnv = process.env
): TelemetryRuntimeConfig {
  const nodeEnvironment = environment['NODE_ENV'];
  const enabled = parseBoolean(
    environment['BRAD_TELEMETRY_ENABLED'],
    'BRAD_TELEMETRY_ENABLED'
  );
  if (!enabled) return disabledConfig(nodeEnvironment);

  const authRaw = environment['BRAD_TELEMETRY_COLLECTOR_AUTH'] ?? 'google_id_token';
  if (authRaw !== 'google_id_token' && authRaw !== 'none') {
    throw new TelemetryConfigError(
      'BRAD_TELEMETRY_COLLECTOR_AUTH must be google_id_token or none'
    );
  }
  const collectorUrlRaw = environment['BRAD_TELEMETRY_COLLECTOR_URL'];
  if (collectorUrlRaw === undefined || collectorUrlRaw === '') {
    throw new TelemetryConfigError('BRAD_TELEMETRY_COLLECTOR_URL is required when telemetry is enabled');
  }
  const collectorUrl = validateCollectorUrl(collectorUrlRaw, authRaw);
  const audienceRaw = environment['BRAD_TELEMETRY_COLLECTOR_AUDIENCE'];
  let collectorAudience: string | undefined;
  if (authRaw === 'google_id_token') {
    const audience = audienceRaw === undefined || audienceRaw === ''
      ? new URL(collectorUrl.origin)
      : parseUrl(audienceRaw, 'BRAD_TELEMETRY_COLLECTOR_AUDIENCE');
    if (audience.protocol !== 'https:') {
      throw new TelemetryConfigError('BRAD_TELEMETRY_COLLECTOR_AUDIENCE must use HTTPS');
    }
    collectorAudience = audience.origin;
  } else if (audienceRaw !== undefined && audienceRaw !== '') {
    collectorAudience = parseUrl(audienceRaw, 'BRAD_TELEMETRY_COLLECTOR_AUDIENCE').origin;
  }

  const iosAppId = environment['BRAD_TELEMETRY_IOS_APP_ID'];
  if (iosAppId !== undefined && iosAppId !== '' && !appIdPattern.test(iosAppId)) {
    throw new TelemetryConfigError('BRAD_TELEMETRY_IOS_APP_ID is invalid');
  }
  const serviceVersionRaw =
    environment['BRAD_TELEMETRY_SERVICE_VERSION'] ??
    environment['K_REVISION'];

  return {
    enabled: true,
    intakeEnabled: true,
    collectorUrl: collectorUrl.origin,
    collectorAudience,
    collectorAuth: authRaw,
    deploymentEnvironment: parseDeploymentEnvironment(
      environment['BRAD_TELEMETRY_DEPLOYMENT_ENVIRONMENT'],
      nodeEnvironment
    ),
    serviceVersion: parseVersion(serviceVersionRaw),
    apiEnvironment: parseApiEnvironment(
      environment['BRAD_TELEMETRY_API_ENVIRONMENT']
    ),
    iosAppId:
      iosAppId === undefined || iosAppId === '' ? undefined : iosAppId,
  };
}

export interface LoadedTelemetryConfig {
  config: TelemetryRuntimeConfig;
  error?: string;
}

export function loadTelemetryConfig(
  environment: NodeJS.ProcessEnv = process.env
): LoadedTelemetryConfig {
  try {
    return { config: readTelemetryConfig(environment) };
  } catch (error) {
    return {
      config: disabledConfig(environment['NODE_ENV']),
      error:
        error instanceof TelemetryConfigError
          ? error.message
          : 'Telemetry configuration is invalid',
    };
  }
}
