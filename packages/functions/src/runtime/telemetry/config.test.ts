import { describe, expect, it } from 'vitest';
import {
  TelemetryConfigError,
  loadTelemetryConfig,
  readTelemetryConfig,
} from './config.js';

describe('telemetry runtime configuration', () => {
  it('stays disabled and export-safe by default', () => {
    expect(readTelemetryConfig({})).toMatchObject({
      enabled: false,
      intakeEnabled: false,
      collectorUrl: undefined,
      deploymentEnvironment: 'development',
    });
  });

  it('parses a hosted HTTPS collector with Google ID token audience', () => {
    const config = readTelemetryConfig({
      NODE_ENV: 'production',
      BRAD_TELEMETRY_ENABLED: 'true',
      BRAD_TELEMETRY_COLLECTOR_URL: 'https://collector.example.run.app',
      BRAD_TELEMETRY_IOS_APP_ID: '1:123:ios:456',
      K_REVISION: 'brad-os-api-00007-abc',
    });
    expect(config).toMatchObject({
      enabled: true,
      intakeEnabled: true,
      collectorUrl: 'https://collector.example.run.app',
      collectorAudience: 'https://collector.example.run.app',
      collectorAuth: 'google_id_token',
      deploymentEnvironment: 'production',
      serviceVersion: 'brad-os-api-00007-abc',
      iosAppId: '1:123:ios:456',
    });
  });

  it('allows loopback without ID tokens only for local development', () => {
    const config = readTelemetryConfig({
      NODE_ENV: 'development',
      BRAD_TELEMETRY_ENABLED: 'true',
      BRAD_TELEMETRY_COLLECTOR_URL: 'http://127.0.0.1:4318',
      BRAD_TELEMETRY_COLLECTOR_AUTH: 'none',
      BRAD_TELEMETRY_DEPLOYMENT_ENVIRONMENT: 'qa',
      BRAD_TELEMETRY_SERVICE_VERSION: 'local',
    });
    expect(config).toMatchObject({
      enabled: true,
      collectorUrl: 'http://127.0.0.1:4318',
      collectorAuth: 'none',
      deploymentEnvironment: 'qa',
      serviceVersion: 'local',
    });
  });

  it.each([
    [{ BRAD_TELEMETRY_ENABLED: 'true' }, 'BRAD_TELEMETRY_COLLECTOR_URL'],
    [
      {
        BRAD_TELEMETRY_ENABLED: 'true',
        BRAD_TELEMETRY_COLLECTOR_URL: 'http://collector.example.com',
      },
      'HTTPS',
    ],
    [
      {
        BRAD_TELEMETRY_ENABLED: 'true',
        BRAD_TELEMETRY_COLLECTOR_URL: 'http://collector.example.com',
        BRAD_TELEMETRY_COLLECTOR_AUTH: 'none',
      },
      'loopback',
    ],
    [
      {
        BRAD_TELEMETRY_ENABLED: 'true',
        BRAD_TELEMETRY_COLLECTOR_URL: 'https://collector.example.run.app/path',
      },
      'path',
    ],
    [
      {
        BRAD_TELEMETRY_ENABLED: 'true',
        BRAD_TELEMETRY_COLLECTOR_URL: 'https://collector.example.run.app',
        BRAD_TELEMETRY_IOS_APP_ID: 'bad app id with spaces',
      },
      'BRAD_TELEMETRY_IOS_APP_ID',
    ],
    [
      {
        BRAD_TELEMETRY_ENABLED: 'maybe',
      },
      'true or false',
    ],
  ])('rejects invalid configuration without echoing values (%#)', (environment, expected) => {
    expect(() => readTelemetryConfig(environment)).toThrowError(TelemetryConfigError);
    try {
      readTelemetryConfig(environment);
    } catch (error) {
      expect(error).toBeInstanceOf(TelemetryConfigError);
      expect(String(error)).toContain(expected);
    }
  });

  it('loads an invalid environment as disabled with a safe diagnostic', () => {
    const loaded = loadTelemetryConfig({
      BRAD_TELEMETRY_ENABLED: 'true',
      BRAD_TELEMETRY_COLLECTOR_URL: 'not-a-url-with-synthetic-value',
    });
    expect(loaded.config.enabled).toBe(false);
    expect(loaded.error).toContain('BRAD_TELEMETRY_COLLECTOR_URL');
    expect(loaded.error).not.toContain('synthetic-value');
  });
});
