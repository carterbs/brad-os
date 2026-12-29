import '../__tests__/supertest-loopback.setup.js';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import request from 'supertest';
import { ConflictError } from '../middleware/error-handler.js';
import type { VacationPreview, VacationSnapshot } from '../types/vacation.js';

const service = vi.hoisted(() => ({
  readVacationSnapshot: vi.fn(),
  previewVacationChange: vi.fn(),
  mutateVacation: vi.fn(),
}));

vi.mock('../middleware/app-check.js', () => ({
  requireAppCheck: (_req: unknown, _res: unknown, next: () => void): void => next(),
}));

vi.mock('../services/vacation.service.js', () => service);

import { vacationsApp } from './vacations.js';

const snapshot: VacationSnapshot = {
  revision: 1,
  planningDate: '2027-01-15',
  planningTimeZone: 'America/New_York',
  verifiedAt: '2027-01-15T15:00:00.000Z',
  windows: [
    {
      id: 'window-1',
      startDate: '2027-01-16',
      lastAwayDate: '2027-01-24',
      scopes: ['training', 'meals'],
    },
  ],
};

const preview: VacationPreview = {
  action: 'create',
  revision: 0,
  planningDate: '2027-01-15',
  planningTimeZone: 'America/New_York',
  verifiedAt: '2027-01-15T15:00:00.000Z',
  effectiveDate: '2027-01-15',
  days: 9,
  returnDate: '2027-01-25',
  phaseBefore: 'off',
  phaseAfter: 'upcoming',
  windowsBefore: [],
  windowsAfter: snapshot.windows,
  targetWindow: snapshot.windows[0] ?? null,
  training: {
    changedDates: [],
    pausedDatesBefore: [],
    pausedDatesAfter: [],
    liftCoverage: 'complete',
    liftIds: [],
    rideIds: [],
    inProgressWorkoutIds: [],
    rideCoverage: {
      status: 'complete',
      coveredFrom: null,
      coveredThrough: null,
      unknownDates: [],
      verifiedThrough: null,
      cacheFetchedAt: null,
    },
  },
  meals: { changedDates: [], pausedDatesBefore: [], pausedDatesAfter: [], weeks: [] },
  unchanged: ['Stored meal plans'],
};

describe('Vacations Handler', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('serves a verified snapshot without public caching', async () => {
    service.readVacationSnapshot.mockResolvedValue(snapshot);
    const response = await request(vacationsApp).get('/');
    expect(response.status).toBe(200);
    expect(response.headers['cache-control']).toBe('private, no-store');
    expect(response.body).toEqual({ success: true, data: snapshot });
  });

  it('previews without invoking a mutation', async () => {
    service.previewVacationChange.mockResolvedValue(preview);
    const body = {
      action: 'create',
      startDate: '2027-01-16',
      lastAwayDate: '2027-01-24',
      scopes: ['training', 'meals'],
    };
    const response = await request(vacationsApp).post('/preview').send(body);
    expect(response.status).toBe(200);
    expect(response.body).toEqual({ success: true, data: preview });
    expect(service.previewVacationChange).toHaveBeenCalledWith(body);
    expect(service.mutateVacation).not.toHaveBeenCalled();
  });

  it('passes a validated idempotent mutation to the policy service', async () => {
    service.mutateVacation.mockResolvedValue(snapshot);
    const body = {
      action: 'create',
      expectedRevision: 0,
      mutationId: 'mutation-1',
      startDate: '2027-01-16',
      lastAwayDate: '2027-01-24',
      scopes: ['training', 'meals'],
    };
    const response = await request(vacationsApp).post('/').send(body);
    expect(response.status).toBe(200);
    expect(response.body).toEqual({ success: true, data: snapshot });
    expect(service.mutateVacation).toHaveBeenCalledWith(body);
  });

  it('rejects malformed requests before calling policy writes', async () => {
    await request(vacationsApp)
      .post('/')
      .send({ action: 'create', expectedRevision: 0, mutationId: 'bad/id', startDate: '2027-01-16', lastAwayDate: '2027-01-24', scopes: ['training'] })
      .expect(400);
    await request(vacationsApp)
      .post('/preview')
      .send({ action: 'create', startDate: '2027-01-16', lastAwayDate: '2027-01-24', scopes: [] })
      .expect(400);
    expect(service.mutateVacation).not.toHaveBeenCalled();
    expect(service.previewVacationChange).not.toHaveBeenCalled();
  });

  it('surfaces stale revision conflicts with the latest snapshot', async () => {
    const latest: VacationSnapshot = { ...snapshot, revision: 2 };
    service.mutateVacation.mockRejectedValue(
      new ConflictError('Vacation policy changed', {
        currentRevision: latest.revision,
        snapshot: latest,
      })
    );
    const response = await request(vacationsApp)
      .post('/')
      .send({
        action: 'cancel',
        windowId: 'window-1',
        expectedRevision: 1,
        mutationId: 'mutation-2',
      });
    expect(response.status).toBe(409);
    expect(response.body).toMatchObject({
      success: false,
      error: {
        code: 'CONFLICT',
        details: { currentRevision: 2, snapshot: { revision: 2 } },
      },
    });
  });

  it('rejects cross-account owner headers', async () => {
    const response = await request(vacationsApp).get('/').set('x-user-id', 'another-user');
    expect(response.status).toBe(403);
    expect(response.body).toMatchObject({ success: false, error: { code: 'FORBIDDEN' } });
    expect(service.readVacationSnapshot).not.toHaveBeenCalled();
  });
});
