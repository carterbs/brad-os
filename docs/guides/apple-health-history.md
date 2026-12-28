# Apple Health History Setup and Verification

Apple Health history is an opt-in extension of Health Sync. It imports daily steps and logged walking minutes, completed workouts, body-fat and lean-mass readings, Apple cardio fitness, one-minute heart-rate recovery, and overnight respiratory rate and wrist temperature.

Apple Health remains the source of truth. Turning off uploads or removing imported data only changes BradOS copies. Routes, location, raw sensor streams, arbitrary HealthKit metadata, and HealthKit UUIDs in product logs/telemetry are never captured. The app's new persisted sync state is stored under Application Support with complete file protection and excluded from device backup.

## Server configuration

The new endpoints live under `/health-sync/history/v1` and require both App Check and a verified Firebase Auth ID token for an externally provisioned owner account. There is no signup flow on the client. Identity fails closed when provisioning is missing.

| Variable | Required | Purpose |
| --- | --- | --- |
| `HEALTH_SYNC_ALLOWED_UID` | Yes for new routes | Firebase Auth UID allowed to read/write Apple Health history. Missing means `503 HEALTH_SYNC_NOT_CONFIGURED` while legacy health-sync endpoints keep working. |
| `HEALTH_SYNC_LEGACY_OWNER_UID` | Optional | Verified UID explicitly allowed to read legacy `default-user` lifting/cycling projections for weekly reconciliation. |
| `HEALTH_SYNC_LEGACY_OWNER_ID` | Optional | Server-side legacy owner document ID (defaults to `default-user` when the UID mapping matches). |
| `HEALTH_SYNC_TEST_AUTH_TOKEN` | Test environments only | Emulator-only test seam. Ignored unless `NODE_ENV != production`, `BRAD_LOCAL_DEV_ONLY=true`, and `FIRESTORE_EMULATOR_HOST` is loopback. |

Provision the owner account in Firebase Auth in the target environment, then set `HEALTH_SYNC_ALLOWED_UID` on Cloud Run / the local standalone API. In the iOS app, open **Profile → Health Sync** and sign in with that provisioned email/password. Do not test with real user exports or shared production records.

## Local verification with synthetic records

1. Run unit validation and the disposable Firestore integration suite:
   ```bash
   npm run validate
   BRAD_IT_API_URL=http://127.0.0.1:15001/api/dev \
     BRAD_IT_API_PORT=15001 BRAD_IT_FIRESTORE_HOST=127.0.0.1:18081 \
     BRAD_IT_EMULATOR_PROJECT=demo-brad-os \
     npm run test:integration:emulator
   ```
   The integration test file `packages/functions/src/__tests__/integration/health-history.integration.test.ts` mounts the real API routes against the disposable Firestore emulator and verifies missing/wrong identity rejection, `x-user-id` isolation, validation, replay, correction, pagination, confirmed deletion, re-enrollment, disconnect, account separation, legacy mapping, and legacy endpoint compatibility.
2. For iOS development, use the synthetic simulator mode (`BRAD_OS_SYNTHETIC_QA=YES` in Debug simulator builds). `SyntheticFixtureURLProtocol` serves deterministic Apple Health history fixtures locally without network access.
3. On a signed physical device with an Apple Watch, configure the nonproduction owner UID and verify:
   - seven same-zone step totals against Health;
   - a new Watch walk appears and a duplicated Strava ride is counted once;
   - real scale, cardio, HR recovery, and sleep samples appear on their actual dates;
   - an actual background update while the app is not foregrounded, and a foreground retry after an interrupted upload.

## Contract notes

- Reporting time zones are named IANA zones pinned at first opt-in; day buckets use local-midnight Calendar arithmetic across DST.
- Daily movement uses HealthKit's default cross-source cumulative sum; independent source totals are never summed manually.
- Cross-midnight walking duration is allocated once using workout pause events when present; otherwise the wall-clock window is scaled to the reported active duration across local days.
- Body fat paired with a same-source weigh-in can derive lean mass; direct lean mass wins and derived readings are marked.
- Overnight breathing observations are selected only from the main sleep component's source inside merged asleep segments, preventing overlap duplication. Wrist temperature is stored as an absolute value and BradOS deviation is displayed separately using the prior 28-night rolling median, requiring seven prior nights from the same source/device revision.
- Weekly activity reconciliation favors BradOS for lifts and Strava for synced rides; low-confidence or ambiguous matches remain visible instead of merging.
- Batch writes are bounded to 200 operations and the platform JSON body limit (~100 KB), are transactionally idempotent by `requestId`, and reject stale writer generations. Deletion increments generation before removing rows and is retryable if interrupted.
