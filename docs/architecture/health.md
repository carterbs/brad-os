# Health

## Data Flow
HealthKitManager -> HealthKitSyncService -> APIClient -> health-sync handler -> recoveryService -> Firestore
HealthView/HealthMetricHistoryView -> HealthMetricHistoryViewModel -> APIClient -> health-sync handler -> Firestore

## iOS Layer
- **Views:**
  - `ios/BradOS/BradOS/Views/Health/HealthView.swift` — main health dashboard
  - `ios/BradOS/BradOS/Views/Profile/HealthSyncView.swift` — sync status/controls
  - `ios/BradOS/BradOS/Views/Profile/HealthMetricHistoryView.swift` — metric history charts
- **ViewModels:** `ios/BradOS/BradOSCore/Sources/BradOSCore/ViewModels/HealthMetricHistoryViewModel.swift`
- **Models:** `ios/BradOS/BradOSCore/Sources/BradOSCore/Models/HealthChartModels.swift`
- **Services:**
  - `ios/BradOS/BradOS/Services/HealthKitManager.swift` — HealthKit data access
  - `ios/BradOS/BradOS/Services/HealthKitManager+SleepRecovery.swift` — sleep/recovery queries
  - `ios/BradOS/BradOS/Services/HealthKitSyncService.swift` — sync orchestration
  - `ios/BradOS/BradOS/Services/HealthKitSyncService+HistorySync.swift` — bulk history sync

## Backend Layer
- **Handlers:**
  - `packages/functions/src/handlers/health-sync.ts` — legacy sync, recovery, weight, HRV, RHR, sleep endpoints
  - `packages/functions/src/handlers/health-sync-history.ts` — versioned `/health-sync/history/v1` endpoints (status, enroll, batches, paginated reads, legacy activities, disconnect, delete)
  - `packages/functions/src/handlers/health.ts` — health check endpoint (status/version)
- **Middleware:** the existing `packages/functions/src/middleware/app-check.ts` protects the entire `/health-sync` mount, including every `/history/v1` route. The new routes derive the fixed single-owner identity (`default-user`) server-side; no Firebase Auth ID token, caller-supplied owner, or provisioning environment variable is used.
- **Services:**
  - `packages/functions/src/services/firestore-recovery.service.ts` — Firestore CRUD for legacy health data
  - `packages/functions/src/services/firestore-health-history.service.ts` — transactional idempotent batch writes, stable pagination, enrollment/generation, disconnect/delete, legacy projections
- **Schemas:** `packages/functions/src/schemas/recovery.schema.ts`, `packages/functions/src/schemas/health-history.schema.ts`
- **iOS history:** `HealthKitManager` history authorization/observers, `HealthKitHistoryQueryEngine` + `HealthKitHistoryReader` typed query seam/reducers, `HealthHistorySyncController` coordinator with app-protected state and a fixed internal single-owner coordinator key, `HealthHistorySyncViewModel`, generalized `HealthMetricHistoryViewModel`, `HealthHistoryViewModel`
- **Types:** `packages/functions/src/types/recovery.ts` — RecoverySnapshot, RecoveryBaseline, WeightEntry

## Firestore Collections
- `users/{uid}/recoverySnapshots` — daily recovery data (HRV, RHR, sleep, score, state) keyed by date
- `users/{uid}/settings/recoveryBaseline` — 60-day rolling median baselines (HRV, RHR)
- `users/{uid}/weightHistory` — weight entries from HealthKit
- `users/{uid}/hrvHistory` — HRV history
- `users/{uid}/rhrHistory` — resting heart rate history
- `users/{uid}/sleepHistory` — sleep data history

Apple Health history uses narrowly scoped collections under the existing environment-partitioned single-owner document `users/default-user`:

- `healthDailyMovement/{YYYY-MM-DD}` — fixed reporting-zone steps, walking minutes, coverage, reducer version
- `healthImportedWorkouts/{HealthKit UUID}` — observed workouts with separate canonical match information
- `healthDiscreteMeasurements/{recordType_sampleId}` — dated body fat, lean mass, VO2 max, HR recovery (units in field names)
- `healthOvernightVitals/{wakeDate}` — sleep window, respiratory median/count, absolute wrist temperature
- `healthHistorySyncState/state` — enrollment generation, reporting zone, coverage bounds, per-group progress, bounded request receipts

The on-device coordinator stores HealthKit anchors, checkpoints, pending batches/work, and sample-to-bucket associations in an app-protected, backup-excluded file (in-memory in synthetic QA).

## Key Endpoints
- `POST /health-sync/sync` — sync recovery snapshot, baseline, and weight from iOS
- `GET /health-sync/recovery` — get recovery snapshot (latest or by date)
- `GET /health-sync/recovery/history` — recovery history
- `GET /health-sync/baseline` — get recovery baseline
- `POST /health-sync/weight/bulk` — bulk weight sync
- `GET /health-sync/weight` — weight history
- `POST /health-sync/hrv/bulk` — bulk HRV sync
- `GET /health-sync/hrv` — HRV history
- `POST /health-sync/rhr/bulk` — bulk RHR sync
- `GET /health-sync/rhr` — RHR history
- `POST /health-sync/sleep/bulk` — bulk sleep sync
- `GET /health-sync/sleep` — sleep history
- `GET /health/` — health check (status, version)
- `GET /health-sync/history/v1/status` — App Check-protected history capability, enrollment, coverage, last commit, deletion state
- `POST /health-sync/history/v1/enroll` — explicit owner writer enrollment / re-enrollment with generation change
- `POST /health-sync/history/v1/batches` — bounded transactional idempotent upserts/deletes/progress
- `GET /health-sync/history/v1/daily-movement|workouts|measurements|overnight-vitals` — stable paginated range reads
- `GET /health-sync/history/v1/legacy-activities` — mapped legacy lift/Strava projections for reconciliation
- `POST /health-sync/history/v1/disconnect`, `DELETE /health-sync/history/v1/data` — stop uploads / retryable removal of BradOS copies

## Notes
- CLI reads use the existing App Check configuration: `brados health-sync status`, `daily-movement`, `workouts`, `measurements` (optional `--record-type`), and `overnight-vitals`. Read commands support `--limit`, `--cursor`, and `--all`; see [Apple Health History Setup](../guides/apple-health-history.md#cli-access) for copyable examples and pagination behavior.
- HealthKit is the source of truth for raw metrics; iOS calculates recovery scores and syncs to Firebase
- Recovery scoring: HRV vs baseline (60-day median), RHR vs baseline, sleep hours/efficiency/deep%
- Recovery states: ready (score >= 70), moderate (50-69), recover (< 50)
- Bulk sync endpoints support batch upsert with date-keyed documents (idempotent)
- Recovery and stored ride data feed the unified Today Coach
- HealthKitSyncService handles both daily sync and historical backfill
- During synchronous app initialization, iOS creates, executes, and retains `HKObserverQuery` observers for HRV SDNN, sleep analysis, resting heart rate, and body mass before any asynchronous authorization reconciliation. It then enables hourly delivery. Observer callbacks always use the light `HealthKitSyncService` path and the existing API endpoints.
- Background wakes run a light sync only: today's recovery snapshot plus seven days of HRV, RHR, sleep, and weight deltas. The 60-day baseline rebuild, 90-day weight sync, and up-to-10-year history backfills remain foreground/manual work.
- Recent deltas still upload if the recovery snapshot cannot be calculated, and background observer delivery is not suppressed by the foreground one-hour throttle.
- Registration, enablement, observer receipt/completion, and background sync outcome are recorded through unified logging under the `HealthKitBackground` category in both Debug and Release builds without logging health values.
- HealthKit background delivery requires the background-delivery entitlement and Background App Refresh on a physical device. It does not run after the user force-quits the app. Watch samples trigger observers only after iOS transfers them into the iPhone HealthKit store, so morning recovery can lag.
- HealthKit background delivery cannot be exercised in Simulator; verify observer wakes and Firebase writes on a signed physical-device build.
- Apple Health history is an opt-in, separately persisted coordinator so legacy history-complete flags do not govern it. Each device starts inactive and requires explicit preview plus cloud-sync consent/take-over. Preview reads 30 days locally without upload; backfill pages month windows newest-to-oldest; anchored observers/catch-up retain anchors only after durable/committed work; deletions rebuild affected daily/nightly buckets from tracked sample membership. The new routes use the existing App Check middleware and fixed single-owner `default-user` identity with no Firebase Auth sign-in; legacy health sync remains unchanged. Physical authorization, background delivery, and real device coverage are verified in internal TestFlight. See [Apple Health History Setup](../guides/apple-health-history.md).

## See Also
- [Today](today.md) — recovery/readiness shown in daily briefing
- [Cycling Data](cycling.md) — recent ride workload used as recovery context
- [Profile](profile.md) — health settings and metric history views
