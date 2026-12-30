# Watch complication

The rectangular **Steps & Training** complication keeps the existing `BradOSNextResume` widget kind so current watch faces can pick up the change. During a workout, the rest timer, resume action, finish prompt or uncertain workout state takes priority. The circular complication keeps its schedule and workout views.

## Reading the pace bar

The fill shows today's steps toward a 10,000-step goal. The tick marks the median number of steps by this local time over the previous seven days. The calculation skips missing days and nonexistent times during daylight saving transitions. If there is no history, the bar has no tick. A dash means today's count is unavailable.

The bottom row changes at noon and 6 p.m. local time.

- Morning shows recovery and sleep when available.
- Afternoon shows whether the user has lifted and stretched. A question mark means the status is unknown.
- Evening shows steps remaining or “Goal reached.”

WidgetKit receives a request to refresh within 15 minutes or sooner at a timeline boundary. The system controls the actual refresh time. A midnight entry clears the prior day's count and metrics even if the next refresh is delayed.

## Where the data comes from

The Watch app requests step read access through `WorkoutManager`. The widget extension uses its HealthKit entitlement and `WatchHealthKitStepsReader` to query cumulative steps directly on the Watch. It skips these queries for circular complications and active workouts.

The phone's `DashboardViewModel` uses recovery, sleep, calendar, lifting and stretching data to publish a date-scoped `WatchDailyGlanceSnapshot`. The phone sends it through `WorkoutApplicationContext` over WatchConnectivity. The Watch saves it alongside workout state in the protected app group. The widget uses only metrics dated today. A change of account clears the stored metrics.

The idle rectangle opens `brados://watch/steps`. The Watch reads HealthKit again to show the difference from the user's usual pace. URLs contain no health values. Privacy redaction hides the metrics and disables the link.

## Verification

Tests cover the day phases, baseline, missing data, goal capping, daylight saving time, midnight rollover, workout precedence, privacy, routing, phone publication, cache isolation and Health access descriptions in both installed bundles. For device QA, grant Steps read access on the Watch, compare against the day's Health total, then tap the complication before and during a workout.
