# Today Dashboard

## Data Flow

TodayDashboardView -> DashboardViewModel (BradOSCore) -> shared APIClient -> factual activity calendar, date-bounded workout schedule, read-only planned cycling calendar, and meal handlers.

## iOS Layer

- `ios/BradOS/BradOS/Views/Today/TodayDashboardView.swift` displays today's activities, workout and finalized meal plan.
- `ios/BradOS/BradOS/Views/Today/ReadinessCard.swift` displays stored recovery data and opens its detail view.
- `ios/BradOS/BradOS/Views/Today/WorkoutDashboardCard.swift` shows workout status.
- `ios/BradOS/BradOS/Views/Today/MealPlanDashboardCard.swift` shows today's meals and prep-ahead entries.
- `ios/BradOS/BradOSCore/Sources/BradOSCore/ViewModels/DashboardViewModel.swift` loads completed calendar activities, exact workout schedule identities, planned cycling events, and meal data independently.
- `GET /workouts/today?date=YYYY-MM-DD` continues the exact in-progress workout first, then returns a pending workout for that local date. `GET /workouts/schedule` supplies dated pending/in-progress identities without making future lifts startable.
- `GET /cycling/planned-rides` requests only bounded Intervals.icu planned ride events using the server-side API key. The server automatically matches plans to recorded rides. Provider events alone earn no credit.
- `TrainingStreakRow` sits between Next and Meal Plan. `TrainingViewModel` loads the [training summary](calendar.md#training-consistency) after schedule refreshes and on return from lifting. Today and Health both open the same calendar.

Calendar activities retain their recorded completion timestamps. Workout navigation opens the selected workout and meal navigation opens the JEV meal tab. Health data remains available through the recovery card and Health tab.

The iOS dashboard no longer requests Today Coach recommendations. Backend retirement is tracked separately.

## See Also

- [Lifting](lifting.md)
- [Cycling Data](cycling.md)
- [Meal Planning](meal-planning.md)
- [Health](health.md)

Intervals.icu event IDs, category, type, `start_date_local`, name, and `moving_time` are read from the provider [API schema](https://intervals.icu/api/v1/docs); Basic API-key authentication and calendar bounds follow the [provider API guide](https://forum.intervals.icu/t/api-access-to-intervals-icu/609). Completion requires an eligible canonical ride. The server resolves competing plans and rides together, including legacy confirmations.
