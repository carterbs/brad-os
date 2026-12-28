# Calendar

## Data Flow
CalendarView -> CalendarViewModel (BradOSCore) -> APIClient -> calendarApp handler -> CalendarService -> Firestore

## iOS Layer
- **Views:** `ios/BradOS/BradOS/Views/Calendar/CalendarView.swift`
- **Shared Components:** `MonthCalendarView`, `DayDetailSheet` (in `Views/History/HistoryView+Components.swift`)
- **ViewModels:** `ios/BradOS/BradOSCore/Sources/BradOSCore/ViewModels/CalendarViewModel.swift`
- **Models:** `ios/BradOS/BradOSCore/Sources/BradOSCore/Models/CalendarActivity.swift` (ActivityType, CalendarActivity, ActivitySummary, CalendarDayData)

## Backend Layer
- **Handlers:** `packages/functions/src/handlers/calendar.ts`
- **Services:** `packages/functions/src/services/calendar.service.ts`
- **Types:** `packages/functions/src/types/calendar.ts`
- **Tests:** `packages/functions/src/handlers/calendar.test.ts`, `packages/functions/src/services/calendar.service.test.ts`

## Firestore Collections
Calendar is read-only -- it aggregates data from:
- `users/{uid}/workouts` -- completed workouts
- `users/{uid}/stretchSessions` -- completed stretch sessions
- `users/{uid}/meditationSessions` -- completed meditation sessions
- `users/{uid}/cyclingActivities` -- completed cycling sessions

## Key Endpoints
- `GET /calendar/:year/:month?tz=<offset>` -- Get all activities for a month, grouped by day

## Notes
- Aggregates four activity types: workout, stretch, meditation, cycling
- Timezone-aware: accepts `tz` query param (minutes offset) to convert UTC timestamps to local dates
- `utcToLocalDate()` helper handles UTC-to-local date conversion
- CalendarView has no activity filter (shows all); HistoryView reuses CalendarViewModel with filter support
- CalendarActivity model lives in BradOSCore (shared between app and widget)

## Training consistency

Today and Health share `TrainingConsistencyView`. Week and month views show daily activity details. The 13-week and six-month views drill into weeks and months. The server calculates all streaks and aggregates. Dates use `TRAINING_TIME_ZONE` (default `America/New_York`) and Monday-start weeks.

| API route | CLI |
| --- | --- |
| `GET /training/consistency` | `brados training consistency` |
| `GET /training/calendar?from=2026-01-01&to=2026-06-30` | `brados training calendar --from 2026-01-01 --to 2026-06-30` |

Use the usual App Check credentials and global `--dev` switch for development. These routes serve BradOS's single owner within the current environment. They reject account overrides. App Check attests the client. Multiple accounts would require user authentication and partitioning the existing lifting and recovery collections.

Both reads return current and best streaks, today’s credits, completed and resolved scheduled sessions over 28 local dates, percentage (null for an empty denominator), pending count, delay flag, first known scheduled date, ride verification date and a scoring revision. Calendar bounds are inclusive, up to 185 days apart. Each entry identifies the activity, plan and scheduled date when applicable, status, reason, credit and adherence effect. Weekly and monthly totals count completed activities on actual dates. Missing buckets have zero completions.

- Each distinct lift or ride adds one, including extras. Only resolved scheduled sessions count toward adherence. Stretching and meditation are calendar-only.
- A next-day completion fulfills its original plan once. The activity appears on its actual day. Streak order and adherence use the scheduled date. Rest days and cancelled plans have no effect.
- A skipped or confirmed missed session resets the streak. A pending session holds it at the last confirmed count. Every read replays stored history so corrections, deletions and late imports affect current and best streaks together.
- Successful bounded Intervals.icu reads archive plans and revisions by provider event ID in the owner's `trainingPlans` collection. Moving an event updates the same plan. Omitting a historical event leaves the archived obligation intact. History before known plans cannot establish missed plans.
- Matching considers the scheduled day and the next day. A provider pairing to a known source identity or prior confirmation takes priority. Next come normalized names and then durations within 15%. Equivalent candidates prefer the scheduled day. Matches must be unique in both directions. Ambiguous rides retain their own credit and are reconsidered on later reads.

See [daily verification](../guides/deploying-cloud-run.md#training-consistency) for rollout and retries.

## See Also
- [History](history.md) — reuses Calendar backend/ViewModel for history views
- [Lifting](lifting.md) — workout dates shown on calendar
- [Stretching](stretching.md) — stretch session dates on calendar
- [Meditation](meditation.md) — meditation dates on calendar
