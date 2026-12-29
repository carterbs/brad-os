mod cli;
mod client;
mod commands;
mod error;
mod lifting;
mod output;
mod telemetry;
mod types;

use clap::Parser;
use std::process;

use cli::{
    Cli, Commands, HealthSyncAction, IngredientsAction, MealplanAction, MealsAction, RecipesAction,
    ShoppinglistAction,
};
use client::ApiClient;
use output::print_error;
use telemetry::contract::CliCommand;
use telemetry::Telemetry;

impl Commands {
    fn telemetry_command(&self) -> CliCommand {
        match self {
            Commands::Training(_) => CliCommand::Training,
            Commands::Lifting(_) => CliCommand::Lifting,
            Commands::Mealplan(_) => CliCommand::Mealplan,
            Commands::Meals(_) => CliCommand::Meals,
            Commands::HealthSync(_) => CliCommand::HealthSync,
            Commands::Shoppinglist(_) => CliCommand::Shoppinglist,
            Commands::Recipes(_) => CliCommand::Recipes,
            Commands::Ingredients(_) => CliCommand::Ingredients,
        }
    }
}

fn run_command(cli: Cli, telemetry: &Telemetry) -> Result<(), error::CliError> {
    let client = ApiClient::from_env_with_telemetry(cli.dev, telemetry.clone())?;

    match cli.command {
        Commands::Training(action) => commands::training::run(&client, action)?,
        Commands::Lifting(command) => command.run(&client)?,
        Commands::Mealplan(cmd) => match cmd.action {
            MealplanAction::Generate {
                week_start,
                policy_revision,
            } => commands::mealplan::generate(&client, week_start.as_deref(), policy_revision)?,
            MealplanAction::Latest {
                compact,
                week_start,
            } => commands::mealplan::latest(&client, compact, week_start.as_deref())?,
            MealplanAction::Get {
                session_id,
                compact,
            } => {
                commands::mealplan::get(&client, &session_id, compact)?;
            }
            MealplanAction::Critique {
                session_id,
                message,
                context_json,
                policy_revision,
            } => {
                commands::mealplan::critique(
                    &client,
                    &session_id,
                    &message,
                    context_json.as_deref(),
                    policy_revision,
                )?;
            }
            MealplanAction::Revise {
                session_id,
                message,
                context_json,
                policy_revision,
            } => {
                commands::mealplan::revise(
                    &client,
                    &session_id,
                    &message,
                    context_json.as_deref(),
                    policy_revision,
                )?;
            }
            MealplanAction::Finalize {
                session_id,
                policy_revision,
            } => {
                commands::mealplan::finalize(&client, &session_id, policy_revision)?;
            }
            MealplanAction::Delete { session_id } => {
                commands::mealplan::delete(&client, &session_id)?;
            }
        },
        Commands::Meals(cmd) => match cmd.action {
            MealsAction::List => commands::meals::list(&client)?,
            MealsAction::Get { id } => commands::meals::get(&client, &id)?,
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
                commands::meals::create(
                    &client,
                    commands::meals::CreateMealRequest {
                        name: &name,
                        meal_type: &meal_type,
                        audience: &audience,
                        effort,
                        has_red_meat,
                        prep_ahead,
                        url: &url,
                        ingredients_json: ingredients_json.as_deref(),
                        steps_json: steps_json.as_deref(),
                    },
                )?;
            }
            MealsAction::Update {
                id,
                name,
                meal_type,
                audience,
                effort,
                has_red_meat,
                no_red_meat,
                prep_ahead,
                no_prep_ahead,
                url,
            } => {
                // Resolve boolean toggle flags
                let red_meat_val = if has_red_meat {
                    Some(true)
                } else if no_red_meat {
                    Some(false)
                } else {
                    None
                };
                let prep_ahead_val = if prep_ahead {
                    Some(true)
                } else if no_prep_ahead {
                    Some(false)
                } else {
                    None
                };

                commands::meals::update(
                    &client,
                    &id,
                    name.as_deref(),
                    meal_type.as_deref(),
                    audience.as_deref(),
                    effort,
                    red_meat_val,
                    prep_ahead_val,
                    url.as_deref(),
                )?;
            }
            MealsAction::Delete { id } => commands::meals::delete(&client, &id)?,
        },
        Commands::HealthSync(cmd) => match cmd.action {
            HealthSyncAction::Status => commands::health_sync_history::status(&client)?,
            HealthSyncAction::DailyMovement { page, start, end } => {
                commands::health_sync_history::daily_movement(&client, page, start, end)?;
            }
            HealthSyncAction::Workouts { page, start, end } => {
                commands::health_sync_history::workouts(&client, page, start, end)?;
            }
            HealthSyncAction::Measurements {
                page,
                start,
                end,
                record_type,
            } => {
                commands::health_sync_history::measurements(
                    &client,
                    page,
                    start,
                    end,
                    record_type,
                )?;
            }
            HealthSyncAction::OvernightVitals { page, start, end } => {
                commands::health_sync_history::overnight_vitals(&client, page, start, end)?;
            }
            HealthSyncAction::Recovery { date } => {
                commands::health_sync::recovery(&client, date.as_deref())?;
            }
            HealthSyncAction::RecoveryHistory { days } => {
                commands::health_sync::recovery_history(&client, days)?;
            }
            HealthSyncAction::Baseline => commands::health_sync::baseline(&client)?,
            HealthSyncAction::Weight { days } => {
                commands::health_sync::weight(&client, days)?;
            }
            HealthSyncAction::Hrv { days } => {
                commands::health_sync::hrv(&client, days)?;
            }
            HealthSyncAction::Rhr { days } => {
                commands::health_sync::rhr(&client, days)?;
            }
            HealthSyncAction::Sleep { days } => {
                commands::health_sync::sleep(&client, days)?;
            }
        },
        Commands::Shoppinglist(cmd) => match cmd.action {
            ShoppinglistAction::Generate { session_id } => {
                commands::shoppinglist::generate(&client, session_id.as_deref())?;
            }
        },
        Commands::Recipes(cmd) => match cmd.action {
            RecipesAction::List => commands::recipes::list(&client)?,
            RecipesAction::Get { id, meal_id } => {
                commands::recipes::get(&client, id.as_deref(), meal_id.as_deref())?;
            }
            RecipesAction::Create {
                meal_id,
                ingredients_json,
                steps_json,
            } => {
                commands::recipes::create(
                    &client,
                    &meal_id,
                    &ingredients_json,
                    steps_json.as_deref(),
                )?;
            }
            RecipesAction::Update {
                id,
                ingredients_json,
                steps_json,
                clear_steps,
            } => {
                commands::recipes::update(
                    &client,
                    &id,
                    ingredients_json.as_deref(),
                    steps_json.as_deref(),
                    clear_steps,
                )?;
            }
            RecipesAction::Delete { id } => commands::recipes::delete(&client, &id)?,
        },
        Commands::Ingredients(cmd) => match cmd.action {
            IngredientsAction::List => commands::ingredients::list(&client)?,
            IngredientsAction::Get { id } => commands::ingredients::get(&client, &id)?,
            IngredientsAction::Create {
                name,
                store_section,
            } => {
                commands::ingredients::create(&client, &name, &store_section)?;
            }
            IngredientsAction::Update {
                id,
                name,
                store_section,
            } => {
                commands::ingredients::update(
                    &client,
                    &id,
                    name.as_deref(),
                    store_section.as_deref(),
                )?;
            }
            IngredientsAction::Delete { id } => commands::ingredients::delete(&client, &id)?,
        },
    }

    Ok(())
}

fn run() -> Result<(), error::CliError> {
    let cli = Cli::parse();
    let telemetry = Telemetry::from_env(cli.dev);
    let command_span = telemetry.start_command(cli.command.telemetry_command());
    let result = run_command(cli, &telemetry);
    command_span.finish(&result);
    telemetry.finish();
    result
}

fn main() {
    match run() {
        Ok(()) => process::exit(0),
        Err(err) => {
            print_error(&err);
            process::exit(1);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_command_maps_to_an_allowlisted_telemetry_name() {
        for (args, expected) in [
            (
                vec!["brados", "training", "consistency"],
                CliCommand::Training,
            ),
            (vec!["brados", "exercises", "list"], CliCommand::Lifting),
            (vec!["brados", "mealplan", "latest"], CliCommand::Mealplan),
            (vec!["brados", "meals", "list"], CliCommand::Meals),
            (
                vec!["brados", "health-sync", "status"],
                CliCommand::HealthSync,
            ),
            (
                vec!["brados", "shoppinglist", "generate"],
                CliCommand::Shoppinglist,
            ),
            (vec!["brados", "recipes", "list"], CliCommand::Recipes),
            (
                vec!["brados", "ingredients", "list"],
                CliCommand::Ingredients,
            ),
        ] {
            let cli = Cli::try_parse_from(args).unwrap();
            assert_eq!(cli.command.telemetry_command(), expected);
        }
    }
}
