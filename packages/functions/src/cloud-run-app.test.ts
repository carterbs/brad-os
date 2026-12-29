import './__tests__/supertest-loopback.setup.js';
import express from 'express';
import request from 'supertest';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.mock('./runtime/logger.js', () => ({
  logger: {
    info: vi.fn(),
    warn: vi.fn(),
    error: vi.fn(),
  },
}));

import { ENDPOINT_MANIFEST } from './endpoint-manifest.js';
import { API_ROUTE_MOUNTS, createApiRouter } from './api-router.js';
import { createCloudRunApp } from './cloud-run-app.js';
import { createMeal, createMealPlanSession } from './__tests__/utils/index.js';

const verifyToken = vi.hoisted(() => vi.fn());
const mealRepository = vi.hoisted(() => ({ findAll: vi.fn() }));
const mealPlanSessionRepository = vi.hoisted(() => ({ findLatest: vi.fn() }));

vi.mock('firebase-admin/app-check', () => ({
  getAppCheck: () => ({ verifyToken }),
}));

vi.mock('./firebase.js', async (importOriginal) => {
  const actual = await importOriginal<typeof import('./firebase.js')>();
  return { ...actual, getFirestoreDb: vi.fn() };
});

vi.mock('./repositories/meal.repository.js', () => ({
  MealRepository: vi.fn(() => mealRepository),
}));

vi.mock('./services/vacation.service.js', async (importOriginal) => ({
  ...(await importOriginal<typeof import('./services/vacation.service.js')>()),
  readVacationSnapshot: vi.fn(async () => ({
    revision: 0,
    planningDate: '2026-09-21',
    planningTimeZone: 'America/New_York',
    verifiedAt: '2026-09-21T12:00:00.000Z',
    windows: [],
  })),
}));

vi.mock('./repositories/mealplan-session.repository.js', () => ({
  MealPlanSessionRepository: vi.fn(() => mealPlanSessionRepository),
}));

describe('unified Cloud Run app', () => {
  afterEach(() => {
    vi.unstubAllEnvs();
  });

  beforeEach(() => {
    verifyToken.mockReset();
    mealRepository.findAll.mockReset();
    mealPlanSessionRepository.findLatest.mockReset();
  });

  it('mounts every manifest route exactly once', () => {
    const expectedRoutes = ENDPOINT_MANIFEST.map(
      (entry) => `${entry.routePath}:${entry.handlerFile}`
    ).sort();
    const actualRoutes = API_ROUTE_MOUNTS.map(
      (entry) => `${entry.routePath}:${entry.handlerFile}`
    ).sort();

    expect(actualRoutes).toEqual(expectedRoutes);
    expect(new Set(actualRoutes).size).toBe(actualRoutes.length);
    expect(createApiRouter()).toBeDefined();
  });

  it('serves shallow health without entering an API environment', async () => {
    const response = await request(createCloudRunApp()).get('/healthz');

    expect(response.status).toBe(200);
    expect(response.body).toEqual({
      success: true,
      data: {
        status: 'healthy',
      },
    });
  });

  it('serves the same health handler in explicit dev and prod contexts', async () => {
    const app = createCloudRunApp();

    const [devResponse, prodResponse] = await Promise.all([
      request(app).get('/api/dev/health'),
      request(app).get('/api/prod/health'),
    ]);

    expect(devResponse.status, JSON.stringify(devResponse.body)).toBe(200);
    expect(prodResponse.status, JSON.stringify(prodResponse.body)).toBe(200);
    expect(devResponse.body.data.environment).toBe('dev');
    expect(prodResponse.body.data.environment).toBe('prod');
    expect(devResponse.body.data.runtime).toBe('cloud-run');
    expect(prodResponse.body.data.runtime).toBe('cloud-run');
    expect(devResponse.headers['x-request-id']).toMatch(/^[0-9a-f-]{36}$/);
    expect(prodResponse.headers['x-request-id']).toMatch(/^[0-9a-f-]{36}$/);
  });

  it('mounts an injected internal task app before the terminal 404', async () => {
    const internalTaskApp = express();
    internalTaskApp.post('/:environment/ping', (req, res) => {
      res.json({ environment: req.params['environment'] });
    });

    const response = await request(createCloudRunApp({ internalTaskApp })).post(
      '/internal/tasks/dev/ping'
    );

    expect(response.status).toBe(200);
    expect(response.body).toEqual({ environment: 'dev' });
  });

  it('exposes only development routes in local-development-only mode', async () => {
    const internalTaskApp = express();
    internalTaskApp.post('/:environment/ping', (req, res) => {
      res.json({ environment: req.params['environment'] });
    });
    const app = createCloudRunApp({
      developmentOnly: true,
      internalTaskApp,
    });

    const [devResponse, prodResponse, internalResponse] = await Promise.all([
      request(app).get('/api/dev/health'),
      request(app).get('/api/prod/health'),
      request(app).post('/internal/tasks/dev/ping'),
    ]);

    expect(devResponse.status).toBe(200);
    expect(devResponse.body.data.environment).toBe('dev');
    expect(prodResponse.status).toBe(404);
    expect(internalResponse.status).toBe(404);
  });

  it.each([
    '/api/staging/health',
    '/api/development/health',
    '/api/prod-health',
    '/debug',
    '/api/dev/unknown',
  ])('fails closed with the standard envelope for %s', async (path) => {
    const response = await request(createCloudRunApp()).get(path);

    expect(response.status).toBe(404);
    expect(response.body).toEqual({
      success: false,
      error: {
        code: 'NOT_FOUND',
        message: 'Route not found',
      },
    });
  });

  it('rejects a production App Check bypass at app creation', () => {
    vi.stubEnv('NODE_ENV', 'production');
    vi.stubEnv('APP_CHECK_BYPASS', 'true');
    vi.stubEnv('FIRESTORE_EMULATOR_HOST', '127.0.0.1:8080');

    expect(() => createCloudRunApp()).toThrow(
      'APP_CHECK_BYPASS cannot be enabled in production'
    );
  });

  it('requires App Check on mounted meal and latest-plan reads', async () => {
    vi.stubEnv('APP_CHECK_BYPASS', 'false');
    const app = createCloudRunApp();
    const [mealsResponse, latestPlanResponse] = await Promise.all([
      request(app).get('/api/dev/meals'),
      request(app).get('/api/dev/mealplans/latest'),
    ]);

    for (const response of [mealsResponse, latestPlanResponse]) {
      expect(response.status).toBe(401);
      expect(response.body).toMatchObject({
        success: false,
        error: { code: 'APP_CHECK_MISSING' },
      });
    }
    expect(verifyToken).not.toHaveBeenCalled();
    expect(mealRepository.findAll).not.toHaveBeenCalled();
    expect(mealPlanSessionRepository.findLatest).not.toHaveBeenCalled();
  });

  it('rejects invalid App Check before mounted meal and latest-plan reads', async () => {
    vi.stubEnv('APP_CHECK_BYPASS', 'false');
    verifyToken.mockRejectedValue(new Error('synthetic invalid token'));
    const app = createCloudRunApp();
    const [mealsResponse, latestPlanResponse] = await Promise.all([
      request(app)
        .get('/api/dev/meals')
        .set('x-firebase-appcheck', 'invalid-synthetic-token'),
      request(app)
        .get('/api/dev/mealplans/latest')
        .set('x-firebase-appcheck', 'invalid-synthetic-token'),
    ]);

    for (const response of [mealsResponse, latestPlanResponse]) {
      expect(response.status).toBe(401);
      expect(response.body).toMatchObject({
        success: false,
        error: { code: 'APP_CHECK_INVALID' },
      });
    }
    expect(verifyToken).toHaveBeenCalledTimes(2);
    expect(verifyToken).toHaveBeenCalledWith('invalid-synthetic-token');
    expect(mealRepository.findAll).not.toHaveBeenCalled();
    expect(mealPlanSessionRepository.findLatest).not.toHaveBeenCalled();
  });

  it('serves mounted meal and latest-plan data after synthetic App Check verification', async () => {
    vi.stubEnv('APP_CHECK_BYPASS', 'false');
    vi.stubEnv('ADULT_BREAKFAST_ENABLED', 'false');
    const meals = [createMeal({ id: 'meal-authenticated', name: 'Synthetic lentil soup' })];
    const latestSession = createMealPlanSession({ id: 'session-authenticated' });
    verifyToken.mockResolvedValue({ appId: 'synthetic-app' });
    mealRepository.findAll.mockResolvedValue(meals);
    mealPlanSessionRepository.findLatest.mockResolvedValue(latestSession);
    const app = createCloudRunApp();
    const [mealsResponse, latestPlanResponse] = await Promise.all([
      request(app)
        .get('/api/dev/meals')
        .set('x-firebase-appcheck', 'valid-synthetic-token'),
      request(app)
        .get('/api/dev/mealplans/latest')
        .set('x-firebase-appcheck', 'valid-synthetic-token'),
    ]);

    expect(mealsResponse.status).toBe(200);
    expect(mealsResponse.body).toEqual({ success: true, data: meals });
    expect(latestPlanResponse.status).toBe(200);
    expect(latestPlanResponse.body).toMatchObject({
      success: true,
      data: {
        id: 'session-authenticated',
        plan: latestSession.plan,
        feature_flags: { adult_breakfast_enabled: false },
      },
    });
    expect(verifyToken).toHaveBeenCalledTimes(2);
    expect(mealRepository.findAll).toHaveBeenCalledOnce();
    expect(mealPlanSessionRepository.findLatest).toHaveBeenCalledOnce();
  });
});
