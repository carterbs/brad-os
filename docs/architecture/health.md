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
- `users/default-user/morningRatings/{YYYY-MM-DD}` — one Watch response per local day, stored separately from mutable recovery snapshots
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
- `POST /health-sync/recovery/ratings` — upsert the local date, 1–5 rating, UTC answer timestamp, and optional morning score
- `GET /health-sync/recovery/ratings` — latest 90 answers, newest first, in the current environment's fixed owner partition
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
- Recovery starts at 75. Compare the trailing 24-hour HRV mean with the median of daily means over the previous 60 local days. The legacy `hrvStdDev` field now carries 1.4826 times the median absolute deviation. A deviation below baseline costs 15 points per unit (up to 45). Above baseline it adds 10 per unit (up to 16). RHR shifts the score by −2.5 per bpm above its personal median, bounded to −30 through +6. Sleep below seven hours costs eight points per missing hour. Longer nights add up to two points. Missing inputs contribute no adjustment. The legacy numeric RHR fallback is flagged with `rhrSource: "baseline"` and hidden as a missing reading.
- The Watch asks “How do you feel?” after iPhone HealthKit reports at least three hours of overnight sleep ending between 04:00 and noon local time. The alert is scheduled for ten minutes after the last asleep sample or as soon as a later morning sync arrives. HealthKit and WatchConnectivity delivery are system-timed. Open the Watch app once to grant notification permission. The Watch also offers a manual Check in button if the sleep signal or alert is absent.
- The Watch stores pending answers locally until WatchConnectivity transfers them. The phone buffers them until the API acknowledges receipt, retrying on foreground and background sync. The rating scale runs from 1 (Exhausted) to 5 (Excellent), with Tired, Okay and Good in between. The captured morning score may be absent, especially with a manual check-in. Ratings are for calibration and do not change the score. No rating values or scores are attached to survey telemetry.
- Recovery states: ready (score >= 70), moderate (50-69), recover (< 50)
- Bulk sync endpoints support batch upsert with date-keyed documents (idempotent)
- Recovery and stored ride data feed the unified Today Coach
- HealthKitSyncService handles both daily sync and historical backfill
- During synchronous app initialization, iOS creates, executes, and retains `HKObserverQuery` observers for HRV SDNN, sleep analysis, resting heart rate, and body mass before any asynchronous authorization reconciliation. It then enables hourly delivery. Observer callbacks always use the light `HealthKitSyncService` path and the existing API endpoints.
- Background wakes sync today's recovery snapshot and seven days of HRV, RHR, sleep, and weight deltas. The phone refreshes a missing, stale or legacy baseline before scoring. The 90-day weight sync and up-to-10-year history backfills remain foreground/manual work.
- Recent deltas still upload if the recovery snapshot cannot be calculated, and background observer delivery is not suppressed by the foreground one-hour throttle.
- Registration, enablement, observer receipt/completion, and background sync outcome are recorded through unified logging under the `HealthKitBackground` category in both Debug and Release builds without logging health values.
- HealthKit background delivery requires the background-delivery entitlement and Background App Refresh on a physical device. It does not run after the user force-quits the app. Watch samples trigger observers only after iOS transfers them into the iPhone HealthKit store, so morning recovery can lag.
- HealthKit background delivery cannot be exercised in Simulator; verify observer wakes and Firebase writes on a signed physical-device build.
- Apple Health history is an opt-in, separately persisted coordinator so legacy history-complete flags do not govern it. Each device starts inactive and requires explicit preview plus cloud-sync consent/take-over. Preview reads 30 days locally without upload; backfill pages month windows newest-to-oldest; anchored observers/catch-up retain anchors only after durable/committed work; deletions rebuild affected daily/nightly buckets from tracked sample membership. The new routes use the existing App Check middleware and fixed single-owner `default-user` identity with no Firebase Auth sign-in; legacy health sync remains unchanged. Physical authorization, background delivery, and real device coverage are verified in internal TestFlight. See [Apple Health History Setup](../guides/apple-health-history.md).

## See Also
- [Today](today.md) — recovery/readiness shown in daily briefing
- [Cycling Data](cycling.md) — recent ride workload used as recovery context
- [Profile](profile.md) — health settings and metric history views
