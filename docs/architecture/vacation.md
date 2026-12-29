# Vacation mode

## Data flow

Profile previews a proposed date range before submitting a mutation. The server evaluates dates in its stored planning zone. The first and last days are inclusive. The first day back follows the last away date even across daylight saving changes. A foreground refresh recomputes the current phase without a scheduled cleanup job.

The API reads the policy for the current environment and owner. Saving checks the expected revision and mutation identity in a transaction. Retrying the same request returns its receipt. An edit based on an older revision requires another review. A preview with incomplete provider coverage cannot give a definitive ride count.

## Key files

- `packages/functions/src/handlers/vacations.ts` handles policy reads, previews and saves.
- `packages/functions/src/services/vacation.service.ts` computes effective segments, date membership and Monday-based meal week masks.
- `packages/functions/src/repositories/vacation.repository.ts` persists revisions, receipts and audit records.
- `packages/functions/src/types/vacation.ts` describes the policy and coverage contract.
- `packages/functions/src/services/training.service.ts` distinguishes scheduled obligations from actual activity. A pause must leave an active session available and preserve completed history.
- `packages/functions/src/services/mealplan-vacation.service.ts` resolves the requested week and guards plan mutations against a concurrent policy change.

## Invariants

The two scopes are independent. Pausing training leaves workout IDs, source schedules, progression and actual records intact. A paused commitment contributes neither credit nor a miss. Pausing meals keeps finalized assignments available for review and excludes away slots from new generation. A session without a verified week must never be rebound to the current Monday on the basis of creation order.

Run the policy and projection tests with `npm run validate`. Use the isolated Firestore emulator to check concurrent writers, stale revisions and duplicate submissions.
