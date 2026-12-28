import '../__tests__/supertest-loopback.setup.js';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import request from 'supertest';
import { type ApiResponse } from '../__tests__/utils/index.js';

const mockHistoryService = vi.hoisted(() => ({
  getHealthHistoryStatus: vi.fn(),
  enrollHealthHistory: vi.fn(),
  commitHealthHistoryBatch: vi.fn(),
  listDailyMovement: vi.fn(),
  listWorkouts: vi.fn(),
  listMeasurements: vi.fn(),
  listOvernightVitals: vi.fn(),
  getLegacyActivitiesForRange: vi.fn(),
  disconnectHealthHistory: vi.fn(),
  deleteHealthHistoryData: vi.fn(),
}));
const mockVerifyToken = vi.hoisted(() => vi.fn());

vi.mock('firebase-admin/app-check', () => ({
  getAppCheck: () => ({ verifyToken: mockVerifyToken }),
}));

vi.mock('../firebase.js', () => ({
  getFirestoreDb: vi.fn(),
  getCollectionName: vi.fn((name: string) => name),
}));

vi.mock('../runtime/logger.js', () => ({
  logger: {
    info: vi.fn(),
    warn: vi.fn(),
    error: vi.fn(),
  },
}));

vi.mock('../services/firestore-recovery.service.js', () => ({
  upsertRecoverySnapshot: vi.fn(),
  upsertRecoveryBaseline: vi.fn(),
  addWeightEntry: vi.fn(),
  addWeightEntries: vi.fn(),
  getRecoverySnapshot: vi.fn(),
  getLatestRecoverySnapshot: vi.fn(),
  getRecoveryHistory: vi.fn(),
  getRecoveryBaseline: vi.fn(),
  getWeightHistory: vi.fn(),
  getLatestWeight: vi.fn(),
  addHRVEntries: vi.fn(),
  getHRVHistory: vi.fn(),
  addRHREntries: vi.fn(),
  getRHRHistory: vi.fn(),
  addSleepEntries: vi.fn(),
  getSleepHistory: vi.fn(),
}));

vi.mock('../services/firestore-health-history.service.js', () => mockHistoryService);

import { createCloudRunApp } from '../cloud-run-app.js';

const HISTORY_ROUTES: Array<{ method: 'get' | 'post' | 'delete'; path: string; body?: unknown }> = [
  { method: 'get', path: '/status' },
  { method: 'post', path: '/enroll', body: { reportingTimeZone: 'America/New_York' } },
  { method: 'post', path: '/batches', body: {} },
  { method: 'get', path: '/daily-movement' },
  { method: 'get', path: '/workouts' },
  { method: 'get', path: '/measurements' },
  { method: 'get', path: '/overnight-vitals' },
  { method: 'get', path: '/legacy-activities?start=2026-03-01&end=2026-03-08' },
  { method: 'post', path: '/disconnect', body: { generation: 1 } },
  { method: 'delete', path: '/data', body: { generation: 1 } },
];

describe('Health Sync history App Check enforcement', () => {
  afterEach(() => {
    vi.unstubAllEnvs();
  });

  beforeEach(() => {
    vi.clearAllMocks();
    vi.stubEnv('APP_CHECK_BYPASS', 'false');
    vi.stubEnv('NODE_ENV', 'test');
    vi.stubEnv('FUNCTIONS_EMULATOR', 'false');
    mockVerifyToken.mockResolvedValue({ appId: 'synthetic-app' });
  });

  it('requires App Check on every new history route even with spoofed identity headers', async () => {
    const app = createCloudRunApp({ developmentOnly: true });
    for (const route of HISTORY_ROUTES) {
      let call = request(app)[route.method](`/api/dev/health-sync/history/v1${route.path}`)
        .set('x-user-id', 'spoofed-owner')
        .set('Authorization', 'Bearer unrelated-token');
      if (route.body !== undefined) {
        call = call.send(route.body as object);
      }
      const response = await call;
      expect(response.status, `${route.method} ${route.path}`).toBe(401);
      expect((response.body as ApiResponse).error?.code).toBe('APP_CHECK_MISSING');
    }
    expect(mockVerifyToken).not.toHaveBeenCalled();
    expect(mockHistoryService.getHealthHistoryStatus).not.toHaveBeenCalled();
    expect(mockHistoryService.enrollHealthHistory).not.toHaveBeenCalled();
    expect(mockHistoryService.commitHealthHistoryBatch).not.toHaveBeenCalled();
    expect(mockHistoryService.getLegacyActivitiesForRange).not.toHaveBeenCalled();
    expect(mockHistoryService.disconnectHealthHistory).not.toHaveBeenCalled();
    expect(mockHistoryService.deleteHealthHistoryData).not.toHaveBeenCalled();
  });

  it('rejects an invalid App Check token without consulting services', async () => {
    mockVerifyToken.mockRejectedValue(new Error('synthetic invalid App Check'));
    const app = createCloudRunApp({ developmentOnly: true });
    const response = await request(app)
      .get('/api/dev/health-sync/history/v1/status')
      .set('x-firebase-appcheck', 'invalid-synthetic-token')
      .set('x-user-id', 'spoofed-owner')
      .set('Authorization', 'Bearer unrelated-token');
    expect(response.status).toBe(401);
    expect((response.body as ApiResponse).error?.code).toBe('APP_CHECK_INVALID');
    expect(mockVerifyToken).toHaveBeenCalledWith('invalid-synthetic-token');
    expect(mockHistoryService.getHealthHistoryStatus).not.toHaveBeenCalled();
  });

  it('accepts valid App Check and still pins the fixed single owner regardless of caller hints', async () => {
    mockHistoryService.getHealthHistoryStatus.mockResolvedValue({
      schemaVersion: 1,
      configured: true,
      enrolled: true,
      enabled: true,
      generation: 3,
      reportingTimeZone: 'America/New_York',
      lastSuccessfulCommitAt: null,
      deletionPending: false,
      disconnectedAt: null,
      groups: {},
    });
    mockHistoryService.getLegacyActivitiesForRange.mockResolvedValue([]);
    const app = createCloudRunApp({ developmentOnly: true });
    const [statusResponse, legacyResponse] = await Promise.all([
      request(app)
        .get('/api/dev/health-sync/history/v1/status?owner=spoofed-owner')
        .set('x-firebase-appcheck', 'valid-synthetic-token')
        .set('x-user-id', 'spoofed-owner')
        .set('Authorization', 'Bearer unrelated-token'),
      request(app)
        .get(
          '/api/dev/health-sync/history/v1/legacy-activities?start=2026-03-01&end=2026-03-08&owner=spoofed-owner'
        )
        .set('x-firebase-appcheck', 'valid-synthetic-token')
        .set('x-user-id', 'spoofed-owner')
        .set('Authorization', 'Bearer unrelated-token'),
    ]);
    expect(statusResponse.status).toBe(200);
    expect(legacyResponse.status).toBe(200);
    expect(mockVerifyToken).toHaveBeenCalledWith('valid-synthetic-token');
    expect(mockVerifyToken).not.toHaveBeenCalledWith('unrelated-token');
    expect(mockHistoryService.getHealthHistoryStatus).toHaveBeenCalledWith('default-user');
    expect(mockHistoryService.getLegacyActivitiesForRange).toHaveBeenCalledWith(
      'default-user',
      '2026-03-01',
      '2026-03-08'
    );
  });
});
