import { describe, expect, it } from 'vitest';
import { isAllowedHttpRoute, normalizeHttpRoute } from './contract.js';

describe('telemetry offline workout route contract', () => {
  it('keeps the batch comparison route distinct from an exercise ID', () => {
    const route = '/api/dev/exercises/previous-sessions';
    expect(normalizeHttpRoute(route)).toBe(route);
  });

  it('normalizes prepare and operation receipt routes without exposing record IDs', () => {
    expect(normalizeHttpRoute('/api/dev/workouts/workout-1/prepare')).toBe(
      '/api/dev/workouts/{id}/prepare'
    );
    expect(normalizeHttpRoute('/api/prod/workouts/workout-1/operations/operation-1')).toBe(
      '/api/prod/workouts/{id}/operations/{id}'
    );
    expect(isAllowedHttpRoute('/api/prod/workouts/{id}/operations/{id}')).toBe(true);
  });
});
