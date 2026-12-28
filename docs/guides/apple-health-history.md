# Apple Health History Setup and Verification

Apple Health history is an opt-in extension of Health Sync. It imports daily steps and logged walking minutes, completed workouts, body-fat and lean-mass readings, Apple cardio fitness, one-minute heart-rate recovery, and overnight respiratory rate and wrist temperature.

Apple Health remains the source of truth. Turning off uploads or removing imported data only changes BradOS copies. Routes, location, raw sensor streams, arbitrary HealthKit metadata, and HealthKit UUIDs in product logs/telemetry are never captured. The app's new persisted sync state is stored under Application Support with complete file protection and excluded from device backup.

## CLI access

The dataset is populated by enabling Apple Health import in the iPhone app and granting its preview and cloud-sync consent. The CLI only reads the imported server copy; it does not query HealthKit or trigger an import. Use the existing App Check setup (`BRADOS_APPCHECK_TOKEN`, optional `BRADOS_API_URL`, and the global `--dev` flag).

```bash
# Enrollment, last successful sync, and per-group coverage metadata.
brados health-sync status

# Daily steps and logged walking minutes, plus overnight vitals by wake date.
brados health-sync daily-movement --start 2026-03-01 --end 2026-03-08 --limit 60
brados health-sync overnight-vitals --start 2026-03-01 --end 2026-03-08

# Imported HealthKit workouts and body measurements.
brados health-sync workouts --start '2026-03-01T00:00:00+02:00' --end '2026-03-08T23:59:59Z'
brados health-sync measurements --record-type body-fat-percentage --limit 100

# Follow every continuation cursor under the same filters.
brados health-sync daily-movement --start 2026-03-01 --end 2026-03-08 --all
```

Omitting `--all` returns one API page: an `items` array and its `nextCursor` (or `null` when complete). Pass that value back with `--cursor` to resume, including when using `--all`, or use `--all` to follow the complete history under the same filters. `--limit` accepts 1-200. Measurement CLI names are `body-fat-percentage`, `lean-body-mass-kg`, `vo2-max`, and `heart-rate-recovery-one-minute`; the CLI maps them to the API's camel-case values. Request failures, malformed pages, and repeated cursors exit non-zero without printing a partial aggregate.

The workout command returns the records imported from HealthKit. A session may also appear in BradOS lifting or Strava data.

## Access model and server configuration

The new endpoints live under `/health-sync/history/v1` and inherit the existing
BradOS App Check middleware from the `/health-sync` mount. There is no separate
Firebase Auth sign-in, owner provisioning environment variable, or account
selection UI. The server derives the established single-owner identity
(`default-user`) itself for every new Firestore record and for canonical legacy
lift/ride lookups, under the existing environment-aware `users` collection
partition (`dev_users` in dev, `users` in prod). Caller-supplied owner hints in
headers (`x-user-id`), an unrelated `Authorization` header, query parameters,
body fields, or a different route cannot switch the owner.

Each phone starts inactive with clean local state and requires the explicit
30-day preview plus cloud sync consent before imports or take-over occur. No
new Cloud Run configuration is required for this feature.

## Local verification with synthetic records

1. Run unit validation and the disposable Firestore integration suite:
   ```bash
   npm run validate
   BRAD_IT_API_URL=http://127.0.0.1:15001/api/dev \
     BRAD_IT_API_PORT=15001 BRAD_IT_FIRESTORE_HOST=127.0.0.1:18081 \
     BRAD_IT_EMULATOR_PROJECT=demo-brad-os \
     npm run test:integration:emulator
   ```
   The integration test file `packages/functions/src/__tests__/integration/health-history.integration.test.ts` mounts the real API routes against the disposable Firestore emulator and verifies the fixed single owner against spoofed headers/query/body and alternate endpoints, validation, replay, correction, pagination, confirmed deletion, re-enrollment, disconnect, legacy projections, and legacy endpoint compatibility. Focused handler tests also verify App Check rejection on every new history route.
2. For iOS development, use the synthetic simulator mode (`BRAD_OS_SYNTHETIC_QA=YES` in Debug simulator builds). `SyntheticFixtureURLProtocol` serves deterministic Apple Health history fixtures locally without network access.
3. The physical authorization, background-delivery, and real-device coverage gate runs in the
   internal TestFlight build with an Apple Watch and synthetic/nonproduction test data:
   - seven same-zone step totals against Health;
   - a new Watch walk appears and a duplicated Strava ride is counted once;
   - real scale, cardio, HR recovery, and sleep samples appear on their actual dates;
   - an actual background update while the app is not foregrounded, and a foreground retry after an interrupted upload.
   App Check is the only network credential; no owner sign-in is required.

## Contract notes

- Reporting time zones are named IANA zones pinned at first opt-in; day buckets use local-midnight Calendar arithmetic across DST.
- Daily movement uses HealthKit's default cross-source cumulative sum; independent source totals are never summed manually.
- Cross-midnight walking duration is allocated once using workout pause events when present; otherwise the wall-clock window is scaled to the reported active duration across local days.
- Body fat paired with a same-source weigh-in can derive lean mass; direct lean mass wins and derived readings are marked.
- Overnight breathing observations are selected only from the main sleep component's source inside merged asleep segments, preventing overlap duplication. Wrist temperature is stored as an absolute value and BradOS deviation is displayed separately using the prior 28-night rolling median, requiring seven prior nights from the same source/device revision.
- Weekly activity reconciliation favors BradOS for lifts and Strava for synced rides; low-confidence or ambiguous matches remain visible instead of merging.
- Batch writes are bounded to 200 operations and the platform JSON body limit (~100 KB), are transactionally idempotent by `requestId`, and reject stale writer generations. Deletion increments generation before removing rows and is retryable if interrupted.
