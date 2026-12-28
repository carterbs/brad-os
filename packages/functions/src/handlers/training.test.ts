import '../__tests__/supertest-loopback.setup.js';
import { expect, it, vi } from 'vitest';
import request from 'supertest';
import { trainingApp } from './training.js';
vi.mock('../middleware/app-check.js', () => ({
  requireAppCheck: (_req: unknown, _res: unknown, next: () => void): void =>
    next(),
}));
vi.mock('../services/training-history.service.js', () => ({
  readTraining: vi.fn(async () => ({ summary: { current: 3 }, entries: [] })),
}));
it('rejects invalid, reversed, oversized ranges and account overrides', async () => {
  for (const path of [
    '?from=2026-02-30&to=2026-03-04',
    '?from=2026-03-01&to=2026-02-01',
    '?from=2025-01-01&to=2026-01-01',
    '?userId=second',
  ]) {
    await request(trainingApp)
      .get('/calendar' + path)
      .expect(400);
  }
  await request(trainingApp)
    .get('/consistency')
    .set('x-user-id', 'second')
    .expect(403);
});
it('serves the same calculation for a single day, six months and summary', async () => {
  await request(trainingApp)
    .get('/consistency')
    .expect(200, { success: true, data: { current: 3 } });
  for (const end of ['01-01', '06-30']) {
    const res = await request(trainingApp)
      .get('/calendar?from=2026-01-01&to=2026-' + end)
      .expect(200);
    expect(res.body).toMatchObject({
      success: true,
      data: { summary: { current: 3 }, entries: [] },
    });
  }
});
