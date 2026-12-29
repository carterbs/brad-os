use clap::{Args, Parser, Subcommand, ValueEnum};

#[derive(Parser, Debug)]
#[command(
    name = "brados",
    about = "CLI for interacting with the BradOS Firebase API"
)]
pub struct Cli {
    /// Use dev endpoints instead of prod
    #[arg(long, global = true)]
    pub dev: bool,

    #[command(subcommand)]
    pub command: Commands,
}

#[derive(Subcommand, Debug)]
pub enum Commands {
    #[command(flatten)]
    Lifting(crate::lifting::Lifting),
    /// Training streak, adherence and activity history
    #[command(subcommand)]
    Training(TrainingAction),
    /// Meal plan operations
    Mealplan(MealplanCmd),
    /// Meals CRUD operations
    Meals(MealsCmd),
    /// Health sync read operations
    HealthSync(HealthSyncCmd),
    /// Shopping list operations
    Shoppinglist(ShoppinglistCmd),
    /// Recipe operations
    Recipes(RecipesCmd),
    /// Ingredient operations
    Ingredients(IngredientsCmd),
}

#[derive(Subcommand, Debug)]
pub enum TrainingAction {
    /// Current and best streak, 28-day adherence and sync state
    Consistency,
    /// Inclusive local dates (YYYY-MM-DD), up to six months
    Calendar {
        #[arg(long)]
        from: String,
        #[arg(long)]
        to: String,
    },
}

#[derive(Parser, Debug)]
pub struct MealplanCmd {
    #[command(subcommand)]
    pub action: MealplanAction,
}

#[derive(Subcommand, Debug)]
pub enum MealplanAction {
    /// Generate a new meal plan
    Generate {
        /// Monday date (YYYY-MM-DD) identifying the target meal plan week
        #[arg(long)]
        week_start: Option<String>,
        /// Last verified vacation policy revision used for stale-write protection
        #[arg(long)]
        policy_revision: Option<u64>,
    },
    /// Get the latest meal plan session
    Latest {
        /// Return saved plan and status without the catalog or conversation history
        #[arg(long)]
        compact: bool,
        /// Return the latest session dated for this Monday (YYYY-MM-DD)
        #[arg(long)]
        week_start: Option<String>,
    },
    /// Get a specific meal plan session
    Get {
        /// Session ID
        session_id: String,
        /// Return saved plan and status without the catalog or conversation history
        #[arg(long)]
        compact: bool,
    },
    /// Critique a meal plan
    Critique {
        /// Session ID
        session_id: String,
        /// Critique message
        message: String,
        /// Structured original request, interpretation, calendar context, and planning week as JSON
        #[arg(long)]
        context_json: Option<String>,
        /// Last verified vacation policy revision used for stale-write protection
        #[arg(long)]
        policy_revision: Option<u64>,
    },
    /// Revise a finalized meal plan
    Revise {
        /// Session ID
        session_id: String,
        /// Revision message
        message: String,
        /// Structured original request, interpretation, calendar context, and planning week as JSON
        #[arg(long)]
        context_json: Option<String>,
        /// Last verified vacation policy revision used for stale-write protection
        #[arg(long)]
        policy_revision: Option<u64>,
    },
    /// Finalize a meal plan
    Finalize {
        /// Session ID
        session_id: String,
        /// Last verified vacation policy revision used for stale-write protection
        #[arg(long)]
        policy_revision: Option<u64>,
    },
    /// Delete a meal plan session
    Delete {
        /// Session ID
        session_id: String,
    },
}

#[derive(Parser, Debug)]
pub struct MealsCmd {
    #[command(subcommand)]
    pub action: MealsAction,
}

#[derive(Subcommand, Debug)]
pub enum MealsAction {
    /// List all meals
    List,
    /// Get a specific meal
    Get {
        /// Meal ID
        id: String,
    },
    /// Create a new meal
    Create {
        /// Meal name
        #[arg(long)]
        name: String,
        /// Meal type (breakfast, lunch, dinner)
        #[arg(long)]
        meal_type: String,
        /// Meal audience (family, adult)
        #[arg(long, default_value = "family")]
        audience: String,
        /// Effort level (1-5)
        #[arg(long)]
        effort: u8,
        /// Whether the meal contains red meat
        #[arg(long, default_value_t = false)]
        has_red_meat: bool,
        /// Whether the meal can be prepped ahead
        #[arg(long, default_value_t = false)]
        prep_ahead: bool,
        /// URL for the recipe
        #[arg(long)]
        url: String,
        /// Ingredients as JSON array: [{"ingredient_id":"...","quantity":4,"unit":"count"}]
        #[arg(long)]
        ingredients_json: Option<String>,
        /// Steps as JSON array: [{"step_number":1,"instruction":"..."}]
        #[arg(long, requires = "ingredients_json")]
        steps_json: Option<String>,
    },
    /// Update an existing meal
    Update {
        /// Meal ID
        id: String,
        /// Meal name
        #[arg(long)]
        name: Option<String>,
        /// Meal type (breakfast, lunch, dinner)
        #[arg(long)]
        meal_type: Option<String>,
        /// Meal audience (family, adult)
        #[arg(long)]
        audience: Option<String>,
        /// Effort level (1-5)
        #[arg(long)]
        effort: Option<u8>,
        /// Set has_red_meat to true
        #[arg(long, conflicts_with = "no_red_meat")]
        has_red_meat: bool,
        /// Set has_red_meat to false
        #[arg(long, conflicts_with = "has_red_meat")]
        no_red_meat: bool,
        /// Set prep_ahead to true
        #[arg(long, conflicts_with = "no_prep_ahead")]
        prep_ahead: bool,
        /// Set prep_ahead to false
        #[arg(long, conflicts_with = "prep_ahead")]
        no_prep_ahead: bool,
        /// URL for the recipe
        #[arg(long)]
        url: Option<String>,
    },
    /// Delete a meal
    Delete {
        /// Meal ID
        id: String,
    },
}

#[derive(Parser, Debug)]
pub struct ShoppinglistCmd {
    #[command(subcommand)]
    pub action: ShoppinglistAction,
}

#[derive(Subcommand, Debug)]
pub enum ShoppinglistAction {
    /// Generate a shopping list
    Generate {
        /// Session ID (defaults to latest session)
        session_id: Option<String>,
    },
}

#[derive(Parser, Debug)]
pub struct HealthSyncCmd {
    #[command(subcommand)]
    pub action: HealthSyncAction,
}

#[derive(Subcommand, Debug)]
pub enum HealthSyncAction {
    /// Get Apple Health history enrollment, last sync, and coverage metadata
    Status,
    /// Get daily steps and logged walking minutes
    DailyMovement {
        #[command(flatten)]
        page: HealthHistoryPageOptions,
        /// Inclusive start date (YYYY-MM-DD)
        #[arg(long)]
        start: Option<String>,
        /// Inclusive end date (YYYY-MM-DD)
        #[arg(long)]
        end: Option<String>,
    },
    /// Get imported Apple Health workout records
    Workouts {
        #[command(flatten)]
        page: HealthHistoryPageOptions,
        /// Inclusive start timestamp (RFC3339)
        #[arg(long)]
        start: Option<String>,
        /// Inclusive end timestamp (RFC3339)
        #[arg(long)]
        end: Option<String>,
    },
    /// Get imported body composition, VO2 max, and heart-rate recovery readings
    Measurements {
        #[command(flatten)]
        page: HealthHistoryPageOptions,
        /// Inclusive start timestamp (RFC3339)
        #[arg(long)]
        start: Option<String>,
        /// Inclusive end timestamp (RFC3339)
        #[arg(long)]
        end: Option<String>,
        /// Restrict results to one measurement type
        #[arg(long)]
        record_type: Option<MeasurementRecordType>,
    },
    /// Get overnight respiratory rate and wrist temperature by wake date
    OvernightVitals {
        #[command(flatten)]
        page: HealthHistoryPageOptions,
        /// Inclusive start wake date (YYYY-MM-DD)
        #[arg(long)]
        start: Option<String>,
        /// Inclusive end wake date (YYYY-MM-DD)
        #[arg(long)]
        end: Option<String>,
    },
    /// Get latest recovery or recovery for a specific date
    Recovery {
        /// Recovery date in YYYY-MM-DD format
        #[arg(long)]
        date: Option<String>,
    },
    /// Get recovery history for the last N days
    RecoveryHistory {
        /// Number of days to fetch
        #[arg(long)]
        days: Option<u16>,
    },
    /// Get the current recovery baseline
    Baseline,
    /// Get latest weight or weight history
    Weight {
        /// Number of days to fetch
        #[arg(long)]
        days: Option<u16>,
    },
    /// Get latest HRV or HRV history
    Hrv {
        /// Number of days to fetch
        #[arg(long)]
        days: Option<u16>,
    },
    /// Get latest resting heart rate or RHR history
    Rhr {
        /// Number of days to fetch
        #[arg(long)]
        days: Option<u16>,
    },
    /// Get latest sleep or sleep history
    Sleep {
        /// Number of days to fetch
        #[arg(long)]
        days: Option<u16>,
    },
}

#[derive(Args, Debug, Clone, PartialEq, Eq)]
pub struct HealthHistoryPageOptions {
    /// Maximum number of items in each API page (1-200)
    #[arg(long, value_parser = parse_history_limit)]
    pub limit: Option<u16>,
    /// Continue reading from a previous page's nextCursor
    #[arg(long)]
    pub cursor: Option<String>,
    /// Follow nextCursor and return all pages with nextCursor set to null
    #[arg(long)]
    pub all: bool,
}

fn parse_history_limit(raw: &str) -> Result<u16, String> {
    let limit = raw
        .parse::<u16>()
        .map_err(|_| "limit must be an integer from 1 to 200".to_string())?;
    if (1..=200).contains(&limit) {
        Ok(limit)
    } else {
        Err("limit must be from 1 to 200".to_string())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, ValueEnum)]
pub enum MeasurementRecordType {
    #[value(name = "body-fat-percentage")]
    BodyFatPercentage,
    #[value(name = "lean-body-mass-kg")]
    LeanBodyMassKg,
    #[value(name = "vo2-max")]
    Vo2Max,
    #[value(name = "heart-rate-recovery-one-minute")]
    HeartRateRecoveryOneMinute,
}

impl MeasurementRecordType {
    pub const fn api_value(self) -> &'static str {
        match self {
            Self::BodyFatPercentage => "bodyFatPercentage",
            Self::LeanBodyMassKg => "leanBodyMassKg",
            Self::Vo2Max => "vo2Max",
            Self::HeartRateRecoveryOneMinute => "heartRateRecoveryOneMinute",
        }
    }
}

#[derive(Parser, Debug)]
pub struct RecipesCmd {
    #[command(subcommand)]
    pub action: RecipesAction,
}

#[derive(Subcommand, Debug)]
pub enum RecipesAction {
    /// List all recipes
    List,
    /// Get a recipe by ID or by meal ID
    Get {
        /// Recipe ID
        #[arg(long, conflicts_with = "meal_id")]
        id: Option<String>,
        /// Meal ID to look up recipe for
        #[arg(long, conflicts_with = "id")]
        meal_id: Option<String>,
    },
    /// Create a new recipe for a meal
    Create {
        /// Meal ID to attach recipe to
        #[arg(long)]
        meal_id: String,
        /// Ingredients as JSON array: [{"ingredient_id":"...","quantity":4,"unit":"count"}]
        #[arg(long)]
        ingredients_json: String,
        /// Steps as JSON array: [{"step_number":1,"instruction":"..."}]
        #[arg(long)]
        steps_json: Option<String>,
    },
    /// Update an existing recipe
    Update {
        /// Recipe ID
        id: String,
        /// Ingredients as JSON array (replaces all ingredients)
        #[arg(long)]
        ingredients_json: Option<String>,
        /// Steps as JSON array (replaces all steps)
        #[arg(long)]
        steps_json: Option<String>,
        /// Clear all steps (set to null)
        #[arg(long, conflicts_with = "steps_json")]
        clear_steps: bool,
    },
    /// Delete a recipe
    Delete {
        /// Recipe ID
        id: String,
    },
}

#[derive(Parser, Debug)]
pub struct IngredientsCmd {
    #[command(subcommand)]
    pub action: IngredientsAction,
}

#[derive(Subcommand, Debug)]
pub enum IngredientsAction {
    /// List all ingredients
    List,
    /// Get an ingredient by ID
    Get {
        /// Ingredient ID
        id: String,
    },
    /// Create a new ingredient
    Create {
        /// Ingredient name
        #[arg(long)]
        name: String,
        /// Store section (valid: Produce, Dairy & Eggs, Meat & Seafood, Deli, Bakery & Bread, Frozen, Canned & Jarred, Pasta & Grains, Snacks & Cereal, Condiments & Spreads, Pantry Staples)
        #[arg(long)]
        store_section: String,
    },
    /// Update an existing ingredient
    Update {
        /// Ingredient ID
        id: String,
        /// Ingredient name
        #[arg(long)]
        name: Option<String>,
        /// Store section
        #[arg(long)]
        store_section: Option<String>,
    },
    /// Delete an ingredient
    Delete {
        /// Ingredient ID
        id: String,
    },
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mealplan_reads_accept_compact_flag_and_default_to_full_output() {
        for compact in [false, true] {
            let mut args = vec!["mealplan", "latest"];
            if compact {
                args.push("--compact");
            }
            assert!(matches!(parse(&args).command, Commands::Mealplan(cmd)
                if matches!(cmd.action, MealplanAction::Latest { compact: value, week_start: None } if value == compact)));
            let mut args = vec!["mealplan", "get", "session"];
            if compact {
                args.push("--compact");
            }
            assert!(matches!(parse(&args).command, Commands::Mealplan(cmd)
                if matches!(cmd.action, MealplanAction::Get { compact: value, ref session_id } if value == compact && session_id == "session")));
        }
    }

    fn parse(args: &[&str]) -> Cli {
        Cli::parse_from(std::iter::once("brados").chain(args.iter().copied()))
    }

    #[test]
    fn parse_mealplan_generate() {
        let cli = parse(&["mealplan", "generate"]);
        assert!(!cli.dev);
        assert!(matches!(cli.command, Commands::Mealplan(ref cmd)
            if matches!(cmd.action, MealplanAction::Generate { week_start: None, policy_revision: None })));
    }

    #[test]
    fn parse_mealplan_dated_week_and_policy_revision_flags() {
        let generate = parse(&[
            "mealplan",
            "generate",
            "--week-start",
            "2027-01-18",
            "--policy-revision",
            "4",
        ]);
        assert!(matches!(generate.command, Commands::Mealplan(ref cmd)
            if matches!(cmd.action, MealplanAction::Generate {
                week_start: Some(ref week),
                policy_revision: Some(4)
            } if week == "2027-01-18")));

        let latest = parse(&["mealplan", "latest", "--week-start", "2027-01-18"]);
        assert!(matches!(latest.command, Commands::Mealplan(ref cmd)
            if matches!(cmd.action, MealplanAction::Latest {
                week_start: Some(ref week),
                ..
            } if week == "2027-01-18")));
    }

    #[test]
    fn parse_dev_meals_list() {
        let cli = parse(&["--dev", "meals", "list"]);
        assert!(cli.dev);
        assert!(matches!(cli.command, Commands::Meals(ref cmd)
            if matches!(cmd.action, MealsAction::List)));
    }

    #[test]
    fn parse_meals_create_with_all_fields() {
        let cli = parse(&[
            "meals",
            "create",
            "--name",
            "Tacos",
            "--meal-type",
            "dinner",
            "--effort",
            "3",
            "--has-red-meat",
            "--url",
            "",
        ]);
        match &cli.command {
            Commands::Meals(cmd) => match &cmd.action {
                MealsAction::Create {
                    name,
                    meal_type,
                    audience,
                    effort,
                    has_red_meat,
                    prep_ahead,
                    url,
                    ingredients_json,
                    steps_json,
                } => {
                    assert_eq!(name, "Tacos");
                    assert_eq!(meal_type, "dinner");
                    assert_eq!(audience, "family");
                    assert_eq!(*effort, 3);
                    assert!(*has_red_meat);
                    assert!(!*prep_ahead);
                    assert_eq!(url, "");
                    assert!(ingredients_json.is_none());
                    assert!(steps_json.is_none());
                }
                _ => panic!("expected Create"),
            },
            _ => panic!("expected Meals"),
        }
    }

    #[test]
    fn parse_meals_create_with_adult_audience() {
        let cli = parse(&[
            "meals",
            "create",
            "--name",
            "Protein Oats",
            "--meal-type",
            "breakfast",
            "--audience",
            "adult",
            "--effort",
            "1",
            "--url",
            "",
        ]);

        match &cli.command {
            Commands::Meals(cmd) => match &cmd.action {
                MealsAction::Create { audience, .. } => {
                    assert_eq!(audience, "adult");
                }
                _ => panic!("expected Create"),
            },
            _ => panic!("expected Meals"),
        }
    }

    #[test]
    fn parse_shoppinglist_generate_no_session() {
        let cli = parse(&["shoppinglist", "generate"]);
        match &cli.command {
            Commands::Shoppinglist(cmd) => match &cmd.action {
                ShoppinglistAction::Generate { session_id } => {
                    assert!(session_id.is_none());
                }
            },
            _ => panic!("expected Shoppinglist"),
        }
    }

    #[test]
    fn parse_shoppinglist_generate_with_session() {
        let cli = parse(&["shoppinglist", "generate", "abc123"]);
        match &cli.command {
            Commands::Shoppinglist(cmd) => match &cmd.action {
                ShoppinglistAction::Generate { session_id } => {
                    assert_eq!(session_id.as_deref(), Some("abc123"));
                }
            },
            _ => panic!("expected Shoppinglist"),
        }
    }

    #[test]
    fn parse_health_sync_recovery_with_date() {
        let cli = parse(&["health-sync", "recovery", "--date", "2026-03-22"]);
        match &cli.command {
            Commands::HealthSync(cmd) => match &cmd.action {
                HealthSyncAction::Recovery { date } => {
                    assert_eq!(date.as_deref(), Some("2026-03-22"));
                }
                _ => panic!("expected Recovery"),
            },
            _ => panic!("expected HealthSync"),
        }
    }

    #[test]
    fn parse_health_sync_weight_days() {
        let cli = parse(&["health-sync", "weight", "--days", "30"]);
        match &cli.command {
            Commands::HealthSync(cmd) => match &cmd.action {
                HealthSyncAction::Weight { days } => {
                    assert_eq!(*days, Some(30));
                }
                _ => panic!("expected Weight"),
            },
            _ => panic!("expected HealthSync"),
        }
    }

    #[test]
    fn parse_health_sync_history_read_with_shared_page_options() {
        let cli = parse(&[
            "--dev",
            "health-sync",
            "daily-movement",
            "--start",
            "2026-03-01",
            "--end",
            "2026-03-08",
            "--limit",
            "200",
            "--cursor",
            "next/page",
            "--all",
        ]);
        assert!(cli.dev);
        match &cli.command {
            Commands::HealthSync(cmd) => match &cmd.action {
                HealthSyncAction::DailyMovement { page, start, end } => {
                    assert_eq!(page.limit, Some(200));
                    assert_eq!(page.cursor.as_deref(), Some("next/page"));
                    assert!(page.all);
                    assert_eq!(start.as_deref(), Some("2026-03-01"));
                    assert_eq!(end.as_deref(), Some("2026-03-08"));
                }
                _ => panic!("expected DailyMovement"),
            },
            _ => panic!("expected HealthSync"),
        }
    }

    #[test]
    fn parse_health_sync_history_measurement_record_types() {
        for (cli_name, expected, api_value) in [
            (
                "body-fat-percentage",
                MeasurementRecordType::BodyFatPercentage,
                "bodyFatPercentage",
            ),
            (
                "lean-body-mass-kg",
                MeasurementRecordType::LeanBodyMassKg,
                "leanBodyMassKg",
            ),
            ("vo2-max", MeasurementRecordType::Vo2Max, "vo2Max"),
            (
                "heart-rate-recovery-one-minute",
                MeasurementRecordType::HeartRateRecoveryOneMinute,
                "heartRateRecoveryOneMinute",
            ),
        ] {
            let cli = parse(&["health-sync", "measurements", "--record-type", cli_name]);
            match &cli.command {
                Commands::HealthSync(cmd) => match &cmd.action {
                    HealthSyncAction::Measurements { record_type, .. } => {
                        assert_eq!(*record_type, Some(expected));
                        assert_eq!(expected.api_value(), api_value);
                    }
                    _ => panic!("expected Measurements"),
                },
                _ => panic!("expected HealthSync"),
            }
        }
    }

    #[test]
    fn history_limit_accepts_one_through_two_hundred_only() {
        assert_eq!(parse_history_limit("1"), Ok(1));
        assert_eq!(parse_history_limit("200"), Ok(200));
        for invalid in ["0", "201", "-1", "not-a-number"] {
            assert!(parse_history_limit(invalid).is_err(), "{invalid}");
        }
    }

    #[test]
    fn parse_mealplan_critique() {
        let cli = parse(&["mealplan", "critique", "sess_1", "swap Monday dinner"]);
        match &cli.command {
            Commands::Mealplan(cmd) => match &cmd.action {
                MealplanAction::Critique {
                    session_id,
                    message,
                    context_json,
                    policy_revision,
                } => {
                    assert_eq!(session_id, "sess_1");
                    assert_eq!(message, "swap Monday dinner");
                    assert!(context_json.is_none());
                    assert!(policy_revision.is_none());
                }
                _ => panic!("expected Critique"),
            },
            _ => panic!("expected Mealplan"),
        }
    }

    #[test]
    fn parse_mealplan_revise() {
        let cli = parse(&["mealplan", "revise", "sess_1", "swap Monday dinner"]);
        match &cli.command {
            Commands::Mealplan(cmd) => match &cmd.action {
                MealplanAction::Revise {
                    session_id,
                    message,
                    context_json,
                    policy_revision,
                } => {
                    assert_eq!(session_id, "sess_1");
                    assert_eq!(message, "swap Monday dinner");
                    assert!(context_json.is_none());
                    assert!(policy_revision.is_none());
                }
                _ => panic!("expected Revise"),
            },
            _ => panic!("expected Mealplan"),
        }
    }

    #[test]
    fn parse_mealplan_delete() {
        let cli = parse(&["mealplan", "delete", "sess_1"]);
        match &cli.command {
            Commands::Mealplan(cmd) => match &cmd.action {
                MealplanAction::Delete { session_id } => {
                    assert_eq!(session_id, "sess_1");
                }
                _ => panic!("expected Delete"),
            },
            _ => panic!("expected Mealplan"),
        }
    }

    #[test]
    fn parse_recipes_list() {
        let cli = parse(&["recipes", "list"]);
        assert!(matches!(cli.command, Commands::Recipes(ref cmd)
            if matches!(cmd.action, RecipesAction::List)));
    }

    #[test]
    fn parse_recipes_get_by_id() {
        let cli = parse(&["recipes", "get", "--id", "recipe_1"]);
        match &cli.command {
            Commands::Recipes(cmd) => match &cmd.action {
                RecipesAction::Get { id, meal_id } => {
                    assert_eq!(id.as_deref(), Some("recipe_1"));
                    assert!(meal_id.is_none());
                }
                _ => panic!("expected Get"),
            },
            _ => panic!("expected Recipes"),
        }
    }

    #[test]
    fn parse_recipes_get_by_meal_id() {
        let cli = parse(&["recipes", "get", "--meal-id", "meal_1"]);
        match &cli.command {
            Commands::Recipes(cmd) => match &cmd.action {
                RecipesAction::Get { id, meal_id } => {
                    assert!(id.is_none());
                    assert_eq!(meal_id.as_deref(), Some("meal_1"));
                }
                _ => panic!("expected Get"),
            },
            _ => panic!("expected Recipes"),
        }
    }

    #[test]
    fn parse_recipes_create() {
        let cli = parse(&[
            "recipes",
            "create",
            "--meal-id",
            "meal_1",
            "--ingredients-json",
            r#"[{"ingredient_id":"ing_1"}]"#,
            "--steps-json",
            r#"[{"step_number":1,"instruction":"Do it"}]"#,
        ]);
        match &cli.command {
            Commands::Recipes(cmd) => match &cmd.action {
                RecipesAction::Create {
                    meal_id,
                    ingredients_json,
                    steps_json,
                } => {
                    assert_eq!(meal_id, "meal_1");
                    assert!(ingredients_json.contains("ing_1"));
                    assert!(steps_json.is_some());
                }
                _ => panic!("expected Create"),
            },
            _ => panic!("expected Recipes"),
        }
    }

    #[test]
    fn parse_recipes_update_with_clear_steps() {
        let cli = parse(&["recipes", "update", "recipe_1", "--clear-steps"]);
        match &cli.command {
            Commands::Recipes(cmd) => match &cmd.action {
                RecipesAction::Update {
                    id,
                    clear_steps,
                    steps_json,
                    ..
                } => {
                    assert_eq!(id, "recipe_1");
                    assert!(*clear_steps);
                    assert!(steps_json.is_none());
                }
                _ => panic!("expected Update"),
            },
            _ => panic!("expected Recipes"),
        }
    }

    #[test]
    fn parse_recipes_delete() {
        let cli = parse(&["recipes", "delete", "recipe_1"]);
        match &cli.command {
            Commands::Recipes(cmd) => match &cmd.action {
                RecipesAction::Delete { id } => {
                    assert_eq!(id, "recipe_1");
                }
                _ => panic!("expected Delete"),
            },
            _ => panic!("expected Recipes"),
        }
    }

    #[test]
    fn parse_ingredients_list() {
        let cli = parse(&["ingredients", "list"]);
        assert!(matches!(cli.command, Commands::Ingredients(ref cmd)
            if matches!(cmd.action, IngredientsAction::List)));
    }

    #[test]
    fn parse_ingredients_get() {
        let cli = parse(&["ingredients", "get", "ing_1"]);
        match &cli.command {
            Commands::Ingredients(cmd) => match &cmd.action {
                IngredientsAction::Get { id } => {
                    assert_eq!(id, "ing_1");
                }
                _ => panic!("expected Get"),
            },
            _ => panic!("expected Ingredients"),
        }
    }

    #[test]
    fn parse_ingredients_create() {
        let cli = parse(&[
            "ingredients",
            "create",
            "--name",
            "Tomatoes",
            "--store-section",
            "Produce",
        ]);
        match &cli.command {
            Commands::Ingredients(cmd) => match &cmd.action {
                IngredientsAction::Create {
                    name,
                    store_section,
                } => {
                    assert_eq!(name, "Tomatoes");
                    assert_eq!(store_section, "Produce");
                }
                _ => panic!("expected Create"),
            },
            _ => panic!("expected Ingredients"),
        }
    }

    #[test]
    fn parse_ingredients_update() {
        let cli = parse(&["ingredients", "update", "ing_1", "--name", "Roma Tomatoes"]);
        match &cli.command {
            Commands::Ingredients(cmd) => match &cmd.action {
                IngredientsAction::Update {
                    id,
                    name,
                    store_section,
                } => {
                    assert_eq!(id, "ing_1");
                    assert_eq!(name.as_deref(), Some("Roma Tomatoes"));
                    assert!(store_section.is_none());
                }
                _ => panic!("expected Update"),
            },
            _ => panic!("expected Ingredients"),
        }
    }

    #[test]
    fn parse_ingredients_delete() {
        let cli = parse(&["ingredients", "delete", "ing_1"]);
        match &cli.command {
            Commands::Ingredients(cmd) => match &cmd.action {
                IngredientsAction::Delete { id } => {
                    assert_eq!(id, "ing_1");
                }
                _ => panic!("expected Delete"),
            },
            _ => panic!("expected Ingredients"),
        }
    }

    #[test]
    fn parse_meals_update_partial() {
        let cli = parse(&["meals", "update", "meal_1", "--name", "New Name"]);
        match &cli.command {
            Commands::Meals(cmd) => match &cmd.action {
                MealsAction::Update {
                    id,
                    name,
                    meal_type,
                    effort,
                    url,
                    ..
                } => {
                    assert_eq!(id, "meal_1");
                    assert_eq!(name.as_deref(), Some("New Name"));
                    assert!(meal_type.is_none());
                    assert!(effort.is_none());
                    assert!(url.is_none());
                }
                _ => panic!("expected Update"),
            },
            _ => panic!("expected Meals"),
        }
    }
}
