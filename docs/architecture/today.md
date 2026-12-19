# Today Dashboard

## Data Flow

TodayDashboardView -> DashboardViewModel (BradOSCore) -> APIClient -> factual calendar, workout and meal handlers.

## iOS Layer

- `ios/BradOS/BradOS/Views/Today/TodayDashboardView.swift` displays today's activities, workout and finalized meal plan.
- `ios/BradOS/BradOS/Views/Today/ReadinessCard.swift` displays stored recovery data and opens its detail view.
- `ios/BradOS/BradOS/Views/Today/WorkoutDashboardCard.swift` shows workout status.
- `ios/BradOS/BradOS/Views/Today/MealPlanDashboardCard.swift` shows today's meals and prep-ahead entries.
- `ios/BradOS/BradOSCore/Sources/BradOSCore/ViewModels/DashboardViewModel.swift` loads calendar activities, workout and meal data independently.

Calendar activities retain their recorded completion timestamps. Workout navigation opens the selected workout and meal navigation opens the JEV meal tab. Health data remains available through the recovery card and Health tab.

The iOS dashboard no longer requests Today Coach recommendations. Backend retirement is tracked separately.

## See Also

- [Lifting](lifting.md)
- [Cycling Data](cycling.md)
- [Meal Planning](meal-planning.md)
- [Health](health.md)
