import { logger } from './logger.js';
import {
  initializeTelemetry,
  loadTelemetryConfig,
} from './telemetry/index.js';

const loaded = loadTelemetryConfig();

if (loaded.error !== undefined) {
  initializeTelemetry(loaded.config);
  logger.warn('Telemetry configuration disabled', {
    event: 'telemetry_config_invalid',
    reason: loaded.error,
  });
} else {
  initializeTelemetry(loaded.config);
}
