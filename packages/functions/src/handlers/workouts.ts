import { rescheduleWorkoutSchema } from '../schemas/workout.schema.js';
import { startWorkoutSchema } from '../schemas/vacation.schema.js';
import { type Request, type Response, type NextFunction } from 'express';
import {
  createWorkoutSchema,
  updateWorkoutSchema,
  createWorkoutSetSchema,
  logWorkoutSetSchema,
  type ApiResponse,
  type Workout,
  type WorkoutSet,
  type CreateWorkoutInput,
  type UpdateWorkoutInput,
  type UpdateWorkoutDTO,
  type LogWorkoutSetInput,
  type OfflineWorkoutOperationsResponse,
  type OfflineWorkoutPackage,
  type OfflineWorkoutReceipt,
  type OfflineWorkoutReceiptQuery,
  type PrepareOfflineWorkoutRequest,
  type SubmitOfflineWorkoutOperationsInput,
  prepareOfflineWorkoutRequestSchema,
  submitOfflineWorkoutOperationsSchema,
  offlineWorkoutReceiptQuerySchema,
} from '../shared.js';
import { validate, validateQuery } from '../middleware/validate.js';
import {
  errorHandler,
  ConflictError,
  NotFoundError,
  ValidationError,
} from '../middleware/error-handler.js';
import { createBaseApp } from '../middleware/create-resource-router.js';
import { asyncHandler } from '../middleware/async-handler.js';
import {
  WorkoutRepository,
  WorkoutSetRepository,
} from '../repositories/index.js';
import {
  getWorkoutService,
  getWorkoutSetService,
  getWorkoutOfflineService,
  type WorkoutWithExercises,
} from '../services/index.js';
import { getFirestoreDb } from '../firebase.js';

const app = createBaseApp('workouts');

// Lazy repository initialization
let workoutRepo: WorkoutRepository | null = null;
let workoutSetRepo: WorkoutSetRepository | null = null;

function getWorkoutRepo(): WorkoutRepository {
  if (workoutRepo === null) {
    workoutRepo = new WorkoutRepository(getFirestoreDb());
  }
  return workoutRepo;
}

function getWorkoutSetRepo(): WorkoutSetRepository {
  if (workoutSetRepo === null) {
    workoutSetRepo = new WorkoutSetRepository(getFirestoreDb());
  }
  return workoutSetRepo;
}

// ============ Workout Routes ============

// GET /workouts/today - exact in-progress continuation or pending workout for a local date
app.get('/today', asyncHandler(async (req: Request, res: Response): Promise<void> => {
  const date = req.query['date'];
  const workout = typeof date === 'string'
    ? await getWorkoutService().getTodaysWorkout(date)
    : await getWorkoutService().getTodaysWorkout();
  const response: ApiResponse<WorkoutWithExercises | null> = { success: true, data: workout };
  res.json(response);
}));

// GET /workouts/schedule?startDate=YYYY-MM-DD&endDate=YYYY-MM-DD
app.get('/schedule', asyncHandler(async (req: Request, res: Response): Promise<void> => {
  const startDate = req.query['startDate'];
  const endDate = req.query['endDate'];
  if (typeof startDate !== 'string' || typeof endDate !== 'string') {
    throw new ValidationError('Schedule date bounds are required.');
  }
  const workouts = await getWorkoutService().getScheduledWorkouts(startDate, endDate);
  const response: ApiResponse<Workout[]> = { success: true, data: workouts };
  res.json(response);
}));

// GET /workouts
app.get('/', asyncHandler(async (_req: Request, res: Response, _next: NextFunction): Promise<void> => {
  const workouts = await getWorkoutRepo().findAll();
  const response: ApiResponse<Workout[]> = { success: true, data: workouts };
  res.json(response);
}));

// GET /workouts/:id - Get workout with all sets grouped by exercise
app.get('/:id', asyncHandler(async (req: Request, res: Response, next: NextFunction): Promise<void> => {
  const service = getWorkoutService();
  const id = req.params['id'];

  if (id === undefined) {
    next(new NotFoundError('Workout', 'unknown'));
    return;
  }

  const workout = await service.getById(id);
  if (workout === null) {
    next(new NotFoundError('Workout', id));
    return;
  }

  const response: ApiResponse<WorkoutWithExercises> = { success: true, data: workout };
  res.json(response);
}));

// POST /workouts/:id/prepare - Build a read-only immutable offline start package
app.post(
  '/:id/prepare',
  validate(prepareOfflineWorkoutRequestSchema),
  asyncHandler(async (req: Request, res: Response, next: NextFunction): Promise<void> => {
    const id = req.params['id'];
    if (id === undefined) {
      next(new NotFoundError('Workout', 'unknown'));
      return;
    }
    const body = req.body as PrepareOfflineWorkoutRequest;
    const pkg = await getWorkoutOfflineService().prepare(id, body);
    const response: ApiResponse<OfflineWorkoutPackage> = { success: true, data: pkg };
    res.json(response);
  })
);

// POST /workouts/:id/operations - Transactionally reconcile offline operation batches
app.post(
  '/:id/operations',
  validate(submitOfflineWorkoutOperationsSchema),
  asyncHandler(async (req: Request, res: Response, next: NextFunction): Promise<void> => {
    const id = req.params['id'];
    if (id === undefined) {
      next(new NotFoundError('Workout', 'unknown'));
      return;
    }
    const body = req.body as SubmitOfflineWorkoutOperationsInput;
    const operations = Array.isArray(body) ? body : body.operations;
    const result = await getWorkoutOfflineService().executeOperations(id, operations);
    const response: ApiResponse<OfflineWorkoutOperationsResponse> = {
      success: true,
      data: result,
    };
    res.json(response);
  })
);

// GET /workouts/:id/operations/:operationId - Look up an accepted operation receipt
app.get(
  '/:id/operations/:operationId',
  validateQuery(offlineWorkoutReceiptQuerySchema),
  asyncHandler(async (req: Request, res: Response, next: NextFunction): Promise<void> => {
    const id = req.params['id'];
    const operationId = req.params['operationId'];
    if (id === undefined || operationId === undefined) {
      next(new NotFoundError('OfflineWorkoutOperation', operationId ?? 'unknown'));
      return;
    }
    const query = req.query as OfflineWorkoutReceiptQuery;
    const receipt = await getWorkoutOfflineService().getOperationReceipt(id, operationId, query);
    const response: ApiResponse<OfflineWorkoutReceipt> = { success: true, data: receipt };
    res.json(response);
  })
);

// POST /workouts
app.post('/', validate(createWorkoutSchema), asyncHandler(async (req: Request, res: Response, _next: NextFunction): Promise<void> => {
  const body = req.body as CreateWorkoutInput;
  const workout = await getWorkoutRepo().create(body);
  const response: ApiResponse<Workout> = { success: true, data: workout };
  res.status(201).json(response);
}));

// PUT /workouts/:id
app.put('/:id', validate(updateWorkoutSchema), asyncHandler(async (req: Request, res: Response, next: NextFunction): Promise<void> => {
  const id = req.params['id'];
  if (id === undefined) {
    next(new NotFoundError('Workout', 'unknown'));
    return;
  }

  const body = req.body as UpdateWorkoutInput;
  const row = await getWorkoutRepo().findVersionedById(id);
  const existing = row?.workout;
  if (existing?.offline !== undefined) {
    throw new ConflictError('Workout is managed by an offline session', {
      reason: 'offline_session_conflict',
      attemptId: existing.offline.attemptId,
      status: existing.offline.status,
    });
  }
  // Filter out undefined values for exactOptionalPropertyTypes compatibility
  const updateData: UpdateWorkoutDTO = {};
  if (body.status !== undefined) updateData.status = body.status;
  if (body.started_at !== undefined) updateData.started_at = body.started_at;
  if (body.completed_at !== undefined) updateData.completed_at = body.completed_at;
  const workout = await getWorkoutRepo().update(id, updateData, row);

  if (workout === null) {
    next(new NotFoundError('Workout', id));
    return;
  }

  const response: ApiResponse<Workout> = { success: true, data: workout };
  res.json(response);
}));

app.put('/:id/reschedule', validate(rescheduleWorkoutSchema), asyncHandler(async (req, res) => {
  const id = req.params['id'];
  if (!id) throw new NotFoundError('Workout', 'unknown');
  const { scheduled_date } = rescheduleWorkoutSchema.parse(req.body);
  const workout = await getWorkoutRepo().reschedule(id, scheduled_date);
  res.json({ success: true, data: workout });
}));

// PUT /workouts/:id/start
app.put('/:id/start', asyncHandler(async (req: Request, res: Response, next: NextFunction): Promise<void> => {
  const service = getWorkoutService();
  const id = req.params['id'];

  if (id === undefined) {
    next(new NotFoundError('Workout', 'unknown'));
    return;
  }

  const options = startWorkoutSchema.parse(req.body ?? {});
  const workout = options.allowPaused !== undefined || options.expectedVacationRevision !== undefined
    ? await service.start(id, options)
    : await service.start(id);
  const response: ApiResponse<Workout> = { success: true, data: workout };
  res.json(response);
}));

// PUT /workouts/:id/complete
app.put('/:id/complete', asyncHandler(async (req: Request, res: Response, next: NextFunction): Promise<void> => {
  const service = getWorkoutService();
  const id = req.params['id'];

  if (id === undefined) {
    next(new NotFoundError('Workout', 'unknown'));
    return;
  }

  const workout = await service.complete(id);
  const response: ApiResponse<Workout> = { success: true, data: workout };
  res.json(response);
}));

// PUT /workouts/:id/skip
app.put('/:id/skip', asyncHandler(async (req: Request, res: Response, next: NextFunction): Promise<void> => {
  const service = getWorkoutService();
  const id = req.params['id'];

  if (id === undefined) {
    next(new NotFoundError('Workout', 'unknown'));
    return;
  }

  const workout = await service.skip(id);
  const response: ApiResponse<Workout> = { success: true, data: workout };
  res.json(response);
}));

// DELETE /workouts/:id
app.delete('/:id', asyncHandler(async (req: Request, res: Response, next: NextFunction): Promise<void> => {
  const id = req.params['id'];
  if (id === undefined) {
    next(new NotFoundError('Workout', 'unknown'));
    return;
  }

  const existing = await getWorkoutRepo().findById(id);
  if (existing?.offline !== undefined) {
    throw new ConflictError('Workout is managed by an offline session', {
      reason: 'offline_session_conflict',
      attemptId: existing.offline.attemptId,
      status: existing.offline.status,
    });
  }
  const deleted = await getWorkoutRepo().delete(id);
  if (!deleted) {
    next(new NotFoundError('Workout', id));
    return;
  }

  res.status(204).send();
}));

// ============ Workout Sets (nested under workouts) ============

// GET /workouts/:workoutId/sets
app.get('/:workoutId/sets', asyncHandler(async (req: Request, res: Response, next: NextFunction): Promise<void> => {
  const workoutId = req.params['workoutId'];
  if (workoutId === undefined) {
    next(new NotFoundError('Workout', 'unknown'));
    return;
  }

  const workout = await getWorkoutRepo().findById(workoutId);
  if (workout === null) {
    next(new NotFoundError('Workout', workoutId));
    return;
  }

  const sets = await getWorkoutSetRepo().findByWorkoutId(workoutId);
  const response: ApiResponse<WorkoutSet[]> = { success: true, data: sets };
  res.json(response);
}));

// POST /workouts/:workoutId/sets
app.post(
  '/:workoutId/sets',
  validate(createWorkoutSetSchema.omit({ workout_id: true })),
  asyncHandler(async (req: Request, res: Response, next: NextFunction): Promise<void> => {
    const workoutId = req.params['workoutId'];
    if (workoutId === undefined) {
      next(new NotFoundError('Workout', 'unknown'));
      return;
    }

    const workout = await getWorkoutRepo().findById(workoutId);
    if (workout === null) {
      next(new NotFoundError('Workout', workoutId));
      return;
    }
    if (workout.offline !== undefined) {
      throw new ConflictError('Workout is managed by an offline session', {
        reason: 'offline_session_conflict',
        attemptId: workout.offline.attemptId,
        status: workout.offline.status,
      });
    }

    const body = req.body as Omit<WorkoutSet, 'id' | 'workout_id' | 'created_at' | 'status' | 'actual_reps' | 'actual_weight'>;
    const set = await getWorkoutSetRepo().create({
      ...body,
      workout_id: workoutId,
    });

    const response: ApiResponse<WorkoutSet> = { success: true, data: set };
    res.status(201).json(response);
  })
);

// PUT /workouts/sets/:id/log (legacy endpoint - use /workout-sets/:id/log instead)
app.put('/sets/:id/log', validate(logWorkoutSetSchema), asyncHandler(async (req: Request, res: Response, next: NextFunction): Promise<void> => {
  const service = getWorkoutSetService();
  const id = req.params['id'];

  if (id === undefined) {
    next(new NotFoundError('WorkoutSet', 'unknown'));
    return;
  }

  const logBody = req.body as LogWorkoutSetInput;
  const set = await service.log(id, {
    actual_reps: logBody.actual_reps,
    actual_weight: logBody.actual_weight,
  });

  const response: ApiResponse<WorkoutSet> = { success: true, data: set };
  res.json(response);
}));

// PUT /workouts/sets/:id/skip (legacy endpoint - use /workout-sets/:id/skip instead)
app.put('/sets/:id/skip', asyncHandler(async (req: Request, res: Response, next: NextFunction): Promise<void> => {
  const service = getWorkoutSetService();
  const id = req.params['id'];

  if (id === undefined) {
    next(new NotFoundError('WorkoutSet', 'unknown'));
    return;
  }

  const set = await service.skip(id);
  const response: ApiResponse<WorkoutSet> = { success: true, data: set };
  res.json(response);
}));

// DELETE /workouts/sets/:id
app.delete('/sets/:id', asyncHandler(async (req: Request, res: Response, next: NextFunction): Promise<void> => {
  const id = req.params['id'];
  if (id === undefined) {
    next(new NotFoundError('WorkoutSet', 'unknown'));
    return;
  }

  const set = await getWorkoutSetRepo().findById(id);
  if (set === null) {
    next(new NotFoundError('WorkoutSet', id));
    return;
  }
  const workout = await getWorkoutRepo().findById(set.workout_id);
  if (workout?.offline !== undefined) {
    throw new ConflictError('Workout is managed by an offline session', {
      reason: 'offline_session_conflict',
      attemptId: workout.offline.attemptId,
      status: workout.offline.status,
    });
  }

  const deleted = await getWorkoutSetRepo().delete(id);
  if (!deleted) {
    next(new NotFoundError('WorkoutSet', id));
    return;
  }

  res.status(204).send();
}));

// ============ Add/Remove Sets ============

// POST /workouts/:workoutId/exercises/:exerciseId/sets/add
app.post(
  '/:workoutId/exercises/:exerciseId/sets/add',
  asyncHandler(async (req: Request, res: Response, next: NextFunction): Promise<void> => {
    const service = getWorkoutSetService();
    const workoutId = req.params['workoutId'];
    const exerciseId = req.params['exerciseId'];

    if (workoutId === undefined) {
      next(new NotFoundError('Workout', 'unknown'));
      return;
    }
    if (exerciseId === undefined) {
      next(new NotFoundError('Exercise', 'unknown'));
      return;
    }

    const result = await service.addSetToExercise(workoutId, exerciseId);
    const response: ApiResponse<typeof result> = { success: true, data: result };
    res.status(201).json(response);
  })
);

// DELETE /workouts/:workoutId/exercises/:exerciseId/sets/remove
app.delete(
  '/:workoutId/exercises/:exerciseId/sets/remove',
  asyncHandler(async (req: Request, res: Response, next: NextFunction): Promise<void> => {
    const service = getWorkoutSetService();
    const workoutId = req.params['workoutId'];
    const exerciseId = req.params['exerciseId'];

    if (workoutId === undefined) {
      next(new NotFoundError('Workout', 'unknown'));
      return;
    }
    if (exerciseId === undefined) {
      next(new NotFoundError('Exercise', 'unknown'));
      return;
    }

    const result = await service.removeSetFromExercise(workoutId, exerciseId);
    const response: ApiResponse<typeof result> = { success: true, data: result };
    res.json(response);
  })
);

app.use(errorHandler);

export const workoutsApp = app;
