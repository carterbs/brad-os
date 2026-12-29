import {
  TELEMETRY_API_ERROR_CODES,
  TELEMETRY_VALIDATION_FIELDS,
  type TelemetryApiErrorCode,
} from '../../types/telemetry.js';
import { telemetryValidationIssueCodes } from './contract.js';

const apiErrorCodes: ReadonlySet<string> = new Set(TELEMETRY_API_ERROR_CODES);

export interface HttpErrorDiagnostics {
  code: TelemetryApiErrorCode;
  validationIssues?: string;
  validationFields?: string;
}

export function summarizeHttpError(body: unknown): HttpErrorDiagnostics {
  if (typeof body !== 'object' || body === null || !('error' in body)) {
    return { code: 'UNCLASSIFIED' };
  }
  const error = body.error;
  if (typeof error !== 'object' || error === null || !('code' in error)) {
    return { code: 'UNCLASSIFIED' };
  }
  const code = typeof error.code === 'string' && apiErrorCodes.has(error.code)
    ? error.code as TelemetryApiErrorCode : 'UNCLASSIFIED';
  if (!('details' in error) || !Array.isArray(error.details)) return { code };

  const issues = new Set<string>();
  const fields = new Set<string>();
  for (const detail of error.details.slice(0, 20) as unknown[]) {
    if (typeof detail !== 'object' || detail === null) continue;
    if ('code' in detail && typeof detail.code === 'string' &&
        telemetryValidationIssueCodes.has(detail.code)) {
      issues.add(detail.code);
    }
    if ('path' in detail && Array.isArray(detail.path)) {
      const field: unknown = detail.path.at(-1);
      if (typeof field === 'string' && TELEMETRY_VALIDATION_FIELDS.has(field)) {
        fields.add(field);
      }
    }
  }
  return {
    code,
    ...(issues.size > 0 ? { validationIssues: [...issues].slice(0, 4).join(',') } : {}),
    ...(fields.size > 0 ? { validationFields: [...fields].slice(0, 4).join(',') } : {}),
  };
}
