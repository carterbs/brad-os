import { createBaseApp } from '../middleware/create-resource-router.js';
import { asyncHandler } from '../middleware/async-handler.js';
import { errorHandler, ValidationError } from '../middleware/error-handler.js';
import {
  trainingRangeSchema,
  summaryQuerySchema,
} from '../schemas/training.schema.js';
import { readTraining } from '../services/training-history.service.js';
import { totals } from '../services/training.service.js';

const app = createBaseApp('training');
// The lifting, meditation and stretch stores are single-owner per environment.
app.use((req, res, next) => {
  const owner = req.get('x-user-id');
  if (owner !== undefined && owner !== 'default-user') {
    res
      .status(403)
      .json({
        success: false,
        error: { code: 'FORBIDDEN', message: 'Invalid training account' },
      });
    return;
  }
  res.set('Cache-Control', 'private, no-store');
  next();
});

app.get(
  '/consistency',
  asyncHandler(async (req, res): Promise<void> => {
    if (!summaryQuerySchema.safeParse(req.query).success)
      throw new ValidationError('Unexpected parameters');
    const { summary } = await readTraining();
    res.json({ success: true, data: summary });
  })
);

app.get(
  '/calendar',
  asyncHandler(async (req, res): Promise<void> => {
    const range = trainingRangeSchema.safeParse(req.query);
    if (!range.success)
      throw new ValidationError(
        'Use ordered YYYY-MM-DD from and to dates up to six months apart'
      );
    const { from, to } = range.data;
    const history = await readTraining(range.data);
    const entries = history.entries.filter(
      (e) => e.date >= from && e.date <= to
    );
    res.json({
      success: true,
      data: {
        summary: history.summary,
        entries,
        weekly: totals(entries, true),
        monthly: totals(entries, false),
      },
    });
  })
);
app.use(errorHandler);
export const trainingApp = app;
