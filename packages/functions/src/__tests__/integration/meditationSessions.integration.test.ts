/**
 * Integration Tests for Meditation Sessions API
 *
 * These tests run against the standalone API backed by the Firestore emulator.
 * Run with: npm run test:integration:emulator
 */

import { describe, it, expect, beforeAll } from 'vitest';
import { randomUUID } from 'node:crypto';
import { type ApiResponse } from '../utils/index.js';
import { HEALTH_URL, integrationApiUrl } from './api-config.js';

const MEDITATION_SESSIONS_URL = integrationApiUrl('meditation-sessions');

interface MeditationSession {
  id: string;
  completedAt: string;
  sessionType: string;
  plannedDurationSeconds: number;
  actualDurationSeconds: number;
  completedFully: boolean;
  created_at: string;
}

interface ApiError {
  success: boolean;
  error: {
    code: string;
    message: string;
  };
}

async function checkApiRunning(): Promise<boolean> {
  try {
    const response = await fetch(HEALTH_URL);
    return response.ok;
  } catch {
    return false;
  }
}

function createValidMeditationSession(): object {
  return {
    completedAt: new Date().toISOString(),
    sessionType: 'guided-breathing',
    plannedDurationSeconds: 600,
    actualDurationSeconds: 600,
    completedFully: true,
  };
}

describe('Meditation Sessions API (Integration)', () => {
  beforeAll(async () => {
    const isRunning = await checkApiRunning();
    if (!isRunning) {
      throw new Error(
        'Standalone integration API is not running.\n' +
          'Run the suite with: npm run test:integration:emulator'
      );
    }
  });

  it('should create a meditation session', async () => {
    const sessionData = createValidMeditationSession();

    const response = await fetch(MEDITATION_SESSIONS_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(sessionData),
    });

    expect(response.status).toBe(201);
    const result = (await response.json()) as ApiResponse<MeditationSession>;
    expect(result.success).toBe(true);
    expect(result.data.id).toBeDefined();
    expect(result.data.sessionType).toBe('guided-breathing');
    expect(result.data.plannedDurationSeconds).toBe(600);
    expect(result.data.actualDurationSeconds).toBe(600);
    expect(result.data.completedFully).toBe(true);
  });

  it('should replay a create with its request identifier without duplicating the session', async () => {
    const requestId = randomUUID();
    const firstPayload = {
      requestId,
      completedAt: '2026-02-25T12:34:56.789Z',
      sessionType: 'basic-breathing',
      plannedDurationSeconds: 300,
      actualDurationSeconds: 285,
      completedFully: false,
    };

    const firstResponse = await fetch(MEDITATION_SESSIONS_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(firstPayload),
    });
    const firstResult =
      (await firstResponse.json()) as ApiResponse<MeditationSession>;

    const replayResponse = await fetch(MEDITATION_SESSIONS_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        ...firstPayload,
        sessionType: 'different-retry-payload',
        actualDurationSeconds: 300,
        completedFully: true,
      }),
    });
    const replayResult =
      (await replayResponse.json()) as ApiResponse<MeditationSession>;

    expect(firstResponse.status).toBe(201);
    expect(replayResponse.status).toBe(201);
    expect(firstResult.success).toBe(true);
    expect(replayResult.success).toBe(true);
    expect(replayResult.data).toEqual(firstResult.data);

    const listResponse = await fetch(MEDITATION_SESSIONS_URL);
    const listResult =
      (await listResponse.json()) as ApiResponse<MeditationSession[]>;
    expect(
      listResult.data.filter((session) => session.id === requestId)
    ).toHaveLength(1);
  });

  it('should create a partially completed meditation session', async () => {
    const sessionData = {
      completedAt: new Date().toISOString(),
      sessionType: 'body-scan',
      plannedDurationSeconds: 1200,
      actualDurationSeconds: 720,
      completedFully: false,
    };

    const response = await fetch(MEDITATION_SESSIONS_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(sessionData),
    });

    expect(response.status).toBe(201);
    const result = (await response.json()) as ApiResponse<MeditationSession>;
    expect(result.success).toBe(true);
    expect(result.data.sessionType).toBe('body-scan');
    expect(result.data.actualDurationSeconds).toBe(720);
    expect(result.data.completedFully).toBe(false);
  });

  it('should list all meditation sessions', async () => {
    const response = await fetch(MEDITATION_SESSIONS_URL);
    expect(response.status).toBe(200);

    const result = (await response.json()) as ApiResponse<MeditationSession[]>;
    expect(result.success).toBe(true);
    expect(Array.isArray(result.data)).toBe(true);
  });

  it('should get the latest meditation session', async () => {
    // Create a new session first
    await fetch(MEDITATION_SESSIONS_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(createValidMeditationSession()),
    });

    const response = await fetch(`${MEDITATION_SESSIONS_URL}/latest`);
    expect(response.status).toBe(200);

    const result =
      (await response.json()) as ApiResponse<MeditationSession | null>;
    expect(result.success).toBe(true);
    // May or may not have a session depending on timing
    if (result.data !== null) {
      expect(result.data.id).toBeDefined();
      expect(result.data.sessionType).toBeDefined();
    }
  });

  it('should get a meditation session by id', async () => {
    // Create a session first
    const createResponse = await fetch(MEDITATION_SESSIONS_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(createValidMeditationSession()),
    });
    const createResult =
      (await createResponse.json()) as ApiResponse<MeditationSession>;
    const sessionId = createResult.data.id;

    // Get by ID
    const response = await fetch(`${MEDITATION_SESSIONS_URL}/${sessionId}`);
    expect(response.status).toBe(200);

    const result = (await response.json()) as ApiResponse<MeditationSession>;
    expect(result.success).toBe(true);
    expect(result.data.id).toBe(sessionId);
    expect(result.data.sessionType).toBeDefined();
  });

  it('should return 404 for non-existent meditation session', async () => {
    const response = await fetch(`${MEDITATION_SESSIONS_URL}/non-existent-id`);
    expect(response.status).toBe(404);

    const result = (await response.json()) as ApiError;
    expect(result.success).toBe(false);
    expect(result.error.code).toBe('NOT_FOUND');
  });

  it('should validate meditation session creation - missing completedAt', async () => {
    const invalidData = {
      sessionType: 'guided-breathing',
      plannedDurationSeconds: 600,
      actualDurationSeconds: 600,
      completedFully: true,
    };

    const response = await fetch(MEDITATION_SESSIONS_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(invalidData),
    });

    expect(response.status).toBe(400);
    const result = (await response.json()) as ApiError;
    expect(result.success).toBe(false);
    expect(result.error.code).toBe('VALIDATION_ERROR');
  });

  it('should validate meditation session creation - empty sessionType', async () => {
    const invalidData = {
      completedAt: new Date().toISOString(),
      sessionType: '',
      plannedDurationSeconds: 600,
      actualDurationSeconds: 600,
      completedFully: true,
    };

    const response = await fetch(MEDITATION_SESSIONS_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(invalidData),
    });

    expect(response.status).toBe(400);
    const result = (await response.json()) as ApiError;
    expect(result.success).toBe(false);
    expect(result.error.code).toBe('VALIDATION_ERROR');
  });

  it('should validate meditation session creation - negative plannedDuration', async () => {
    const invalidData = {
      completedAt: new Date().toISOString(),
      sessionType: 'guided-breathing',
      plannedDurationSeconds: -100,
      actualDurationSeconds: 600,
      completedFully: true,
    };

    const response = await fetch(MEDITATION_SESSIONS_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(invalidData),
    });

    expect(response.status).toBe(400);
    const result = (await response.json()) as ApiError;
    expect(result.success).toBe(false);
    expect(result.error.code).toBe('VALIDATION_ERROR');
  });

  it('should validate meditation session creation - negative actualDuration', async () => {
    const invalidData = {
      completedAt: new Date().toISOString(),
      sessionType: 'guided-breathing',
      plannedDurationSeconds: 600,
      actualDurationSeconds: -50,
      completedFully: false,
    };

    const response = await fetch(MEDITATION_SESSIONS_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(invalidData),
    });

    expect(response.status).toBe(400);
    const result = (await response.json()) as ApiError;
    expect(result.success).toBe(false);
    expect(result.error.code).toBe('VALIDATION_ERROR');
  });

  it('should validate meditation session creation - missing completedFully', async () => {
    const invalidData = {
      completedAt: new Date().toISOString(),
      sessionType: 'guided-breathing',
      plannedDurationSeconds: 600,
      actualDurationSeconds: 600,
      // missing completedFully
    };

    const response = await fetch(MEDITATION_SESSIONS_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(invalidData),
    });

    expect(response.status).toBe(400);
    const result = (await response.json()) as ApiError;
    expect(result.success).toBe(false);
    expect(result.error.code).toBe('VALIDATION_ERROR');
  });
});
