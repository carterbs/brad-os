import type { Request, Response } from 'express';
import { createBaseApp } from '../middleware/create-resource-router.js';
import { asyncHandler } from '../middleware/async-handler.js';
import { errorHandler } from '../middleware/error-handler.js';
import { validate } from '../middleware/validate.js';
import {
  vacationMutationSchema,
  vacationPreviewSchema,
  type VacationChangeInput,
  type VacationMutationInput,
} from '../shared.js';
import type { VacationPreview, VacationSnapshot } from '../shared.js';
import {
  mutateVacation,
  previewVacationChange,
  readVacationSnapshot,
} from '../services/vacation.service.js';

const app = createBaseApp('vacations');

app.use((req, res, next) => {
  const owner = req.get('x-user-id');
  if (owner !== undefined && owner !== 'default-user') {
    res.status(403).json({
      success: false,
      error: { code: 'FORBIDDEN', message: 'Invalid vacation account' },
    });
    return;
  }
  res.set('Cache-Control', 'private, no-store');
  next();
});

app.get(
  '/',
  asyncHandler(async (_req: Request, res: Response): Promise<void> => {
    const snapshot = await readVacationSnapshot();
    res.json({ success: true, data: snapshot });
  })
);

app.post(
  '/preview',
  validate(vacationPreviewSchema),
  asyncHandler(async (req: Request, res: Response): Promise<void> => {
    const preview: VacationPreview = await previewVacationChange(req.body as VacationChangeInput);
    res.json({ success: true, data: preview });
  })
);

app.post(
  '/',
  validate(vacationMutationSchema),
  asyncHandler(async (req: Request, res: Response): Promise<void> => {
    const snapshot: VacationSnapshot = await mutateVacation(req.body as VacationMutationInput);
    res.json({ success: true, data: snapshot });
  })
);

app.use(errorHandler);

export const vacationsApp = app;
