# Lifting

## Data Flow
View -> AppState/WorkoutStateManager -> APIClient -> Firebase Hosting -> Cloud Run Express Handler -> Service -> Firestore

## iOS Layer
- **Views:**
  - `ios/BradOS/BradOS/Views/Lifting/LiftingTabView.swift` — tab container (Meso, Plans, Exercises)
  - `ios/BradOS/BradOS/Views/Lifting/MesoView.swift` — active mesocycle view
  - `ios/BradOS/BradOS/Views/Lifting/MesoView+Components.swift` — mesocycle UI components
  - `ios/BradOS/BradOS/Views/Lifting/PlansView.swift` — plan list/management
  - `ios/BradOS/BradOS/Views/Lifting/PlansView+Components.swift` — plan UI components
  - `ios/BradOS/BradOS/Views/Lifting/ExercisesView.swift` — exercise library
  - `ios/BradOS/BradOS/Views/Lifting/ExerciseHistoryView.swift` — per-exercise history
  - `ios/BradOS/BradOS/Views/Lifting/WorkoutView.swift` — active workout tracking
  - `ios/BradOS/BradOS/Views/Lifting/WorkoutView+UI.swift` — workout UI components
  - `ios/BradOS/BradOS/Views/Lifting/WorkoutView+Actions.swift` — workout action handlers
  - `ios/BradOS/BradOS/Views/Lifting/WorkoutView+State.swift` — local state helpers & rest timer
  - `ios/BradOS/BradOS/Views/Lifting/WorkoutSetViews.swift` — individual set logging UI
- **ViewModels:**
  - `ios/BradOS/BradOSCore/Sources/BradOSCore/ViewModels/ExercisesViewModel.swift` — exercise list logic
  - `ios/BradOS/BradOS/ViewModels/ExerciseHistoryViewModel.swift` — exercise history logic
- **Models:**
  - `ios/BradOS/BradOSCore/Sources/BradOSCore/Models/Workout.swift` — Workout, WorkoutSet types
  - `ios/BradOS/BradOSCore/Sources/BradOSCore/Models/Exercise.swift` — Exercise type
  - `ios/BradOS/BradOSCore/Sources/BradOSCore/Services/WorkoutStateManager.swift` — pending edits & rest timer

## Offline Watch starts

The Watch can start an older plan while the phone refreshes upcoming workouts.
The phone keeps the full server package for each unexpired plan, even after
removing it from the schedule. A saved attempt keeps its package past expiry.
For 24 hours, the phone reuses a valid package when the source revision and
time zone are unchanged.

If a start lost its server package before handoff, the phone checks for an
accepted receipt in the same scope. Without a receipt, it prepares the workout
again and compares the entire Watch plan before replaying the original start.
The server checks the original package ID against the full contents. A plan
mismatch leaves the logged sets on the device for review. A successful retry
preserves the original operation IDs so the server can recognize duplicates.

## Lifting Live Activity

The existing widget extension renders one local, read-only ActivityKit activity
for the active workout. The Lock Screen and Dynamic Island use
`brados://lifting/workout/<workout-id>` to reopen that exact workout. Dismissing
an activity leaves the workout active and suppresses recreation for that workout.
Finishing or skipping the workout ends its activity. The in-app workout remains
usable when system Live Activities are disabled.

- `WorkoutView+Actions.swift` obtains the server-confirmed workout. Accepted
  reads are the source for the phone, Watch context, and Live Activity after
  workout mutations. Optimistic set edits stay in the app until verified.
- `RestTimerManager.swift` owns the persisted rest timer and the rest
  notification. It sends revision-ordered `RestTimerSnapshot` values to the
  Watch and coordinator. The timer’s absolute deadline is independent of the
  ordering of exercises and sets.
- `LiftingLiveActivityCoordinator.swift` serializes ActivityKit publication and
  reconciles surviving activities on launch. `LiftingLiveActivityState.swift`
  derives the next pending set from the verified workout, then pairs it with
  valid rest for that workout. The extension renders the countdown and workout
  elapsed from absolute timestamps. A rest within 15 seconds of expiry can
  use limited iOS background time to publish Ready through the existing timer.
  ActivityKit controls redraws while the app is suspended. The activity signals
  when the workout status needs verification.
- Profile’s **Show workout details on Lock Screen** preference defaults to off.
  This omits exercise identity, name, weight, and reps from the payload. Set
  position, rest status, and elapsed time remain visible. Disabling the setting
  also redacts an existing activity.

[Follow-up implementation plan](../../thoughts/shared/plans/active/2026-12-29-lifting-live-activity.md) ·
[Synthetic simulator QA](../guides/ios-build-and-run.md#synthetic-offline-qa)

## Backend Layer
- **Handlers:**
  - `packages/functions/src/handlers/exercises.ts` — exercise CRUD + history
  - `packages/functions/src/handlers/plans.ts` — plan CRUD + days + day exercises
  - `packages/functions/src/handlers/mesocycles.ts` — mesocycle lifecycle (create/start/complete/cancel)
  - `packages/functions/src/handlers/workouts.ts` — workout CRUD + start/complete/skip + sets
  - `packages/functions/src/handlers/workoutSets.ts` — set log/skip/unlog
- **Services:**
  - `packages/functions/src/services/workout.service.ts` — workout creation & completion logic
  - `packages/functions/src/services/workout-set.service.ts` — set logging with progression
  - `packages/functions/src/services/workout-offline.service.ts` — read-only offline package preparation, transactional operation reconciliation, receipt lookup, and durable completion effects
  - `packages/functions/src/services/mesocycle.service.ts` — mesocycle start (generates workouts)
  - `packages/functions/src/services/progression.service.ts` — progressive overload calculations
  - `packages/functions/src/services/dynamic-progression.service.ts` — dynamic weight/rep adjustments
  - `packages/functions/src/services/plan-modification.service.ts` — mid-cycle plan changes
- **Repositories:**
  - `packages/functions/src/repositories/exercise.repository.ts`
  - `packages/functions/src/repositories/plan.repository.ts`
  - `packages/functions/src/repositories/plan-day.repository.ts`
  - `packages/functions/src/repositories/plan-day-exercise.repository.ts`
  - `packages/functions/src/repositories/mesocycle.repository.ts`
  - `packages/functions/src/repositories/workout.repository.ts`
  - `packages/functions/src/repositories/workout-set.repository.ts`
  - `packages/functions/src/repositories/workout-offline.repository.ts`
- **Schemas:**
  - `packages/functions/src/schemas/exercise.schema.ts`
  - `packages/functions/src/schemas/plan.schema.ts`
  - `packages/functions/src/schemas/mesocycle.schema.ts`
  - `packages/functions/src/schemas/workout.schema.ts`
  - `packages/functions/src/schemas/workout-offline.schema.ts`
- **Types:**
  - `packages/functions/src/types/progression.ts` — ExerciseProgression, WeekTargets, NextWeekResponse
  - `packages/functions/src/types/plan-modification.ts` — mid-cycle modification types

## Firestore Collections
- `exercises` — exercise library (default + custom)
- `plans` — workout plan templates
- `plan_days` — days within a plan
- `plan_day_exercises` — exercises configured per plan day
- `mesocycles` — 6-week training blocks
- `workouts` — individual workout instances
- `workout_sets` — sets within workouts
- `workout_offline_operations` — idempotent offline operation receipts keyed by operation ID
- `workout_offline_attempts` — scoped offline attempt state, package snapshot, set mappings, and removed-set tombstones
- `workout_offline_effects` — durable completion effect records applied once with canonical completion

## Key Endpoints
- `GET /api/exercises` — list all (default + custom)
- `GET /api/exercises/:id/history` — full history for the individual exercise detail screen
- `POST /api/exercises/previous-sessions` — the workout screen sends up to 100 `exercise_ids` and an `exclude_workout_id`. Each unique ID gets a row in request order with its last logged session or an explicit null. The repository queries sets for up to 30 exercises at a time and fetches parent dates together. Each lift must have a completed set with actual weight and reps, even if the previous workout ended early.
- `GET /api/exercises/:id/previous-session` — single-exercise retry and compatibility with older servers. The workout screen publishes comparisons together after loading them in parallel with equipment setup.
- `POST /api/plans` — create plan with days/exercises
- `POST /api/mesocycles` — create mesocycle from plan
- `PUT /api/mesocycles/:id/start` — start mesocycle (generates workouts)
- `GET /api/workouts/today` — get today's workout
- `POST /api/workouts/:id/prepare` — build an immutable offline start package without mutating workout state
- `POST /api/workouts/:id/operations` — transactionally reconcile offline start/set/order/complete operations
- `GET /api/workouts/:id/operations/:operationId` — look up an accepted operation receipt
- `PUT /api/workouts/:id/start` — begin workout
- `PUT /api/workouts/:id/complete` — finish workout
- `PUT /api/workout-sets/:id/log` — log weight/reps for a set
- `PUT /api/workout-sets/:id/skip` — skip a set

## Notes
- Progressive overload: odd weeks +1 rep, even weeks +weight (default 5 lbs per exercise)
- Mesocycle = 6 training weeks + 1 deload week (50% volume)
- Offline reconciliation is idempotent by operation ID and revision/sequence; a higher writer generation fences the old owner. Prepare writes nothing, and legacy online workout/set mutations return `409` while an offline attempt owns the workout.
- WorkoutView uses @State-based local state (no separate ViewModel class) with WorkoutStateManager for pending edits
- LiftingTabView has 3 sub-tabs: Meso (active cycle), Plans (templates), Exercises (library)

## See Also
- [Cycling Data](cycling.md) — recent ride workload informs cross-domain recovery guidance
- [Today](today.md) — workout data shown in daily briefing
- [Stretching](stretching.md) — post-workout stretch prompt

## Trainer CLI

The CLI prints JSON to stdout. Use IDs from command results in subsequent calls. Lifting weights and increments are in pounds. Use the global `--dev` flag to select the development API.

```sh
brados exercises create --name "Front squat" --weight-increment 5
brados plans create --name "Strength"
brados plan-day create PLAN_ID --file lower-a.json
brados mesocycles create --plan-id PLAN_ID --start-date 2030-01-07 --weeks 10
brados mesocycles start MESOCYCLE_ID
brados calendar 2030-01
brados workouts get WORKOUT_ID
brados workouts start WORKOUT_ID
brados workout-sets log SET_ID --actual-reps 8 --actual-weight 135
brados workouts complete WORKOUT_ID
brados exercises history EXERCISE_ID
```

A plan-day definition contains the ordered lift list. Sunday is weekday 0. For example, `lower-a.json` can contain:

```json
{
  "name": "Lower A",
  "day_of_week": 1,
  "sort_order": 0,
  "exercises": [
    {"exercise_id": "EXERCISE_ID", "sets": 3, "reps": 8, "weight": 135,
     "min_reps": 6, "max_reps": 10, "rest_seconds": 120}
  ]
}
```

Use `plan-day get PLAN_ID DAY_ID` for an editable definition, then `plan-day edit PLAN_ID DAY_ID --file lower-a.json` to replace it. Use `--file -` to read JSON from stdin. The API validates the lift IDs and commits the template and eligible active-block sessions in one transaction. The response identifies the day and the affected workouts. An edit preserves recorded sets and sessions already underway.

`POST /mesocycles` accepts `plan_id`, `start_date` and optional positive integer `duration_weeks`. That count includes the final deload week. Omitting it selects seven weeks, including for clients and records predating the field. A one-week block consists of one deload week. Starting the block generates its dated workouts. The block keeps its own duration independently of its plan.

Use `brados workouts reschedule WORKOUT_ID --date YYYY-MM-DD` to move one pending session. The API accepts `PUT /workouts/:id/reschedule` with `{"scheduled_date":"2030-01-10"}`. Sets, progression week, and other sessions keep their values. Subsequent plan-day edits respect the individual date. An already started, completed, or skipped workout returns HTTP 409.
