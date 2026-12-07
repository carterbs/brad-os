use crate::{
    client::{extract_data, ApiClient},
    error::CliError,
    output::print_success,
};
use clap::Subcommand;
use serde_json::{json, Value};
use std::io::Read;

fn invalid(msg: impl ToString) -> CliError {
    CliError::Api {
        code: "INVALID_INPUT".into(),
        message: msg.to_string(),
    }
}

fn identifier(input: &str) -> Result<String, String> {
    if input.is_empty()
        || matches!(input, "." | "..")
        || !input
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
    {
        return Err("expected a BradOS document ID".into());
    }
    Ok(input.into())
}

fn definition(file: &str) -> Result<Value, CliError> {
    let input: Box<dyn Read> = if file == "-" {
        Box::new(std::io::stdin())
    } else {
        Box::new(std::fs::File::open(file).map_err(invalid)?)
    };
    serde_json::from_reader(input).map_err(invalid)
}

fn fields(mut body: Value) -> Result<Value, CliError> {
    let object = body.as_object_mut().expect("command fields form an object");
    object.retain(|_, value| !value.is_null());
    if object.is_empty() {
        return Err(invalid("provide at least one field to edit"));
    }
    Ok(body)
}

#[derive(Subcommand, Debug)]
pub enum Lifting {
    /// Manage the lift catalog and read progression history
    #[command(subcommand)]
    Exercises(Exercises),
    /// Manage lifting plans
    #[command(subcommand)]
    Plans(Plans),
    /// Manage ordered lifting templates within a plan
    #[command(subcommand)]
    PlanDay(PlanDay),
    /// Create and run training blocks
    #[command(subcommand)]
    Mesocycles(Mesocycles),
    /// Read lifting sessions and perform workouts
    #[command(subcommand)]
    Workouts(Workouts),
    /// Log, skip, or undo a set
    #[command(subcommand)]
    WorkoutSets(WorkoutSets),
    /// Show lifting sessions for a local calendar month, including scheduled sessions
    Calendar {
        /// YYYY-MM (defaults to the current local month)
        month: Option<String>,
    },
}

impl Lifting {
    pub fn run(self, client: &ApiClient) -> Result<(), CliError> {
        let response = match self {
            Self::Exercises(cmd) => cmd.request(client)?,
            Self::Plans(cmd) => cmd.request(client)?,
            Self::PlanDay(cmd) => cmd.request(client)?,
            Self::Mesocycles(cmd) => cmd.request(client)?,
            Self::Workouts(cmd) => cmd.request(client)?,
            Self::WorkoutSets(cmd) => cmd.request(client)?,
            Self::Calendar { month } => {
                let month = match month {
                    Some(month) => month,
                    None => {
                        let now = time::OffsetDateTime::now_local().map_err(invalid)?;
                        format!("{:04}-{:02}", now.year(), u8::from(now.month()))
                    }
                };
                if month.len() != 7
                    || !month.as_bytes()[..4].iter().all(u8::is_ascii_digit)
                    || month.as_bytes()[4] != b'-'
                    || !month.as_bytes()[5..].iter().all(u8::is_ascii_digit)
                    || !matches!(
                        month.get(5..).and_then(|v| v.parse::<u8>().ok()),
                        Some(1..=12)
                    )
                {
                    return Err(invalid("expected a month in YYYY-MM format"));
                }
                calendar(client, &month)?
            }
        };
        let data: Value = extract_data(response)?;
        print_success(&data);
        Ok(())
    }
}

fn history(client: &ApiClient) -> Result<Value, CliError> {
    let mut rows: Vec<Value> = extract_data(client.get("/workouts")?)?;
    rows.retain(|row| row["status"] == "completed");
    rows.sort_by(|a, b| b["completed_at"].as_str().cmp(&a["completed_at"].as_str()));
    Ok(json!({"success":true,"data":rows}))
}

fn calendar(client: &ApiClient, month: &str) -> Result<Value, CliError> {
    let offset = time::UtcOffset::current_local_offset()
        .map_err(invalid)?
        .whole_minutes();
    let path = format!("/calendar/{}/{}?tz={offset}", &month[..4], &month[5..]);
    let past: Value = extract_data(client.get(&path)?)?;
    let active: Value = extract_data(client.get("/mesocycles/active")?)?;
    let mut sessions = Vec::new();
    if let Some(days) = past["days"].as_object() {
        for day in days.values() {
            for event in day["activities"].as_array().into_iter().flatten() {
                if event["type"] == "workout" {
                    sessions.push(json!({"id":event["id"].as_str().and_then(|id| id.strip_prefix("workout-")),
                        "date":event["date"], "status":"completed", "plan_day_name":event["summary"]["dayName"]}));
                }
            }
        }
    }
    for week in active["weeks"].as_array().into_iter().flatten() {
        for workout in week["workouts"].as_array().into_iter().flatten() {
            if workout["status"] != "completed"
                && workout["scheduled_date"]
                    .as_str()
                    .is_some_and(|date| date.starts_with(month))
            {
                sessions.push(json!({"id":workout["id"],"date":workout["scheduled_date"],
                    "status":workout["status"], "plan_day_name":workout["plan_day_name"]}));
            }
        }
    }
    sessions.sort_by(|a, b| a["date"].as_str().cmp(&b["date"].as_str()));
    Ok(json!({"success":true,"data":sessions}))
}

#[derive(Subcommand, Debug)]
pub enum Exercises {
    List,
    Get {
        #[arg(value_parser=identifier)]
        id: String,
    },
    History {
        #[arg(value_parser=identifier)]
        id: String,
    },
    Create {
        #[arg(long)]
        name: String,
        #[arg(long)]
        weight_increment: Option<f64>,
    },
    Edit {
        #[arg(value_parser=identifier)]
        id: String,
        #[arg(long)]
        name: Option<String>,
        #[arg(long)]
        weight_increment: Option<f64>,
    },
    Delete {
        #[arg(value_parser=identifier)]
        id: String,
    },
}
impl Exercises {
    fn request(self, client: &ApiClient) -> Result<Value, CliError> {
        match self {
            Self::List => client.get("/exercises"),
            Self::Get { id } => client.get(&format!("/exercises/{id}")),
            Self::History { id } => client.get(&format!("/exercises/{id}/history")),
            Self::Create {
                name,
                weight_increment,
            } => client.post_json(
                "/exercises",
                &fields(json!({"name":name, "weight_increment":weight_increment}))?,
            ),
            Self::Edit {
                id,
                name,
                weight_increment,
            } => client.put_json(
                &format!("/exercises/{id}"),
                &fields(json!({"name":name, "weight_increment":weight_increment}))?,
            ),
            Self::Delete { id } => client.delete(&format!("/exercises/{id}")),
        }
    }
}

#[derive(Subcommand, Debug)]
pub enum Plans {
    List,
    Get {
        #[arg(value_parser=identifier)]
        id: String,
    },
    Create {
        #[arg(long)]
        name: String,
        #[arg(long)]
        duration_weeks: Option<u32>,
    },
    Edit {
        #[arg(value_parser=identifier)]
        id: String,
        #[arg(long)]
        name: Option<String>,
        #[arg(long)]
        duration_weeks: Option<u32>,
    },
    Delete {
        #[arg(value_parser=identifier)]
        id: String,
    },
}
impl Plans {
    fn request(self, client: &ApiClient) -> Result<Value, CliError> {
        match self {
            Self::List => client.get("/plans"),
            Self::Get { id } => client.get(&format!("/plans/{id}")),
            Self::Create {
                name,
                duration_weeks,
            } => client.post_json(
                "/plans",
                &fields(json!({"name":name, "duration_weeks":duration_weeks}))?,
            ),
            Self::Edit {
                id,
                name,
                duration_weeks,
            } => client.put_json(
                &format!("/plans/{id}"),
                &fields(json!({"name":name, "duration_weeks":duration_weeks}))?,
            ),
            Self::Delete { id } => client.delete(&format!("/plans/{id}")),
        }
    }
}

#[derive(Subcommand, Debug)]
pub enum PlanDay {
    List {
        #[arg(value_parser=identifier)]
        plan_id: String,
    },
    Get {
        #[arg(value_parser=identifier)]
        plan_id: String,
        #[arg(value_parser=identifier)]
        day_id: String,
    },
    Create {
        #[arg(value_parser=identifier)]
        plan_id: String,
        /// Whole plan day as JSON. Use - for stdin.
        #[arg(long)]
        file: String,
    },
    Edit {
        #[arg(value_parser=identifier)]
        plan_id: String,
        #[arg(value_parser=identifier)]
        day_id: String,
        /// Whole plan day as JSON. Use - for stdin.
        #[arg(long)]
        file: String,
    },
    Delete {
        #[arg(value_parser=identifier)]
        plan_id: String,
        #[arg(value_parser=identifier)]
        day_id: String,
    },
}
impl PlanDay {
    fn request(self, client: &ApiClient) -> Result<Value, CliError> {
        match self {
            Self::List { plan_id } => client.get(&format!("/plans/{plan_id}/days")),
            Self::Get { plan_id, day_id } => {
                client.get(&format!("/plans/{plan_id}/days/{day_id}/definition"))
            }
            Self::Create { plan_id, file } => client.post_json(
                &format!("/plans/{plan_id}/days/definition"),
                &definition(&file)?,
            ),
            Self::Edit {
                plan_id,
                day_id,
                file,
            } => client.put_json(
                &format!("/plans/{plan_id}/days/{day_id}/definition"),
                &definition(&file)?,
            ),
            Self::Delete { plan_id, day_id } => {
                client.delete(&format!("/plans/{plan_id}/days/{day_id}/definition"))
            }
        }
    }
}

#[derive(Subcommand, Debug)]
pub enum Mesocycles {
    List,
    Get {
        #[arg(value_parser=identifier)]
        id: String,
    },
    Active,
    Create {
        #[arg(long)]
        plan_id: String,
        #[arg(long)]
        start_date: String,
        /// Total weeks including the final deload week (default 7)
        #[arg(long, alias = "duration-weeks", value_parser = clap::value_parser!(u32).range(1..))]
        weeks: Option<u32>,
    },
    Start {
        #[arg(value_parser=identifier)]
        id: String,
    },
    Complete {
        #[arg(value_parser=identifier)]
        id: String,
    },
    Cancel {
        #[arg(value_parser=identifier)]
        id: String,
    },
}
impl Mesocycles {
    fn request(self, client: &ApiClient) -> Result<Value, CliError> {
        match self {
            Self::List => client.get("/mesocycles"),
            Self::Get { id } => client.get(&format!("/mesocycles/{id}")),
            Self::Active => client.get("/mesocycles/active"),
            Self::Create {
                plan_id,
                start_date,
                weeks,
            } => client.post_json(
                "/mesocycles",
                &fields(
                    json!({"plan_id":plan_id, "start_date":start_date,"duration_weeks":weeks}),
                )?,
            ),
            Self::Start { id } => client.put_json(&format!("/mesocycles/{id}/start"), &json!({})),
            Self::Complete { id } => {
                client.put_json(&format!("/mesocycles/{id}/complete"), &json!({}))
            }
            Self::Cancel { id } => client.put_json(&format!("/mesocycles/{id}/cancel"), &json!({})),
        }
    }
}

#[derive(Subcommand, Debug)]
pub enum Workouts {
    List,
    Get {
        #[arg(value_parser=identifier)]
        id: String,
    },
    Today,
    /// Move this unstarted session to a calendar date, keeping its training week and sets
    Reschedule {
        #[arg(value_parser=identifier)]
        id: String,
        /// New scheduled date, YYYY-MM-DD
        #[arg(long)]
        date: String,
    },
    Start {
        #[arg(value_parser=identifier)]
        id: String,
    },
    Complete {
        #[arg(value_parser=identifier)]
        id: String,
    },
    Skip {
        #[arg(value_parser=identifier)]
        id: String,
    },
    AddSet {
        #[arg(value_parser=identifier)]
        id: String,
        #[arg(value_parser=identifier)]
        exercise_id: String,
    },
    RemoveSet {
        #[arg(value_parser=identifier)]
        id: String,
        #[arg(value_parser=identifier)]
        exercise_id: String,
    },
}
impl Workouts {
    fn request(self, client: &ApiClient) -> Result<Value, CliError> {
        match self {
            Self::List => history(client),
            Self::Get { id } => client.get(&format!("/workouts/{id}")),
            Self::Today => client.get("/workouts/today"),
            Self::Reschedule { id, date } => client.put_json(
                &format!("/workouts/{id}/reschedule"),
                &json!({"scheduled_date": date}),
            ),
            Self::Start { id } => client.put_json(&format!("/workouts/{id}/start"), &json!({})),
            Self::Complete { id } => {
                client.put_json(&format!("/workouts/{id}/complete"), &json!({}))
            }
            Self::Skip { id } => client.put_json(&format!("/workouts/{id}/skip"), &json!({})),
            Self::AddSet { id, exercise_id } => client.post_json(
                &format!("/workouts/{id}/exercises/{exercise_id}/sets/add"),
                &json!({}),
            ),
            Self::RemoveSet { id, exercise_id } => client.delete(&format!(
                "/workouts/{id}/exercises/{exercise_id}/sets/remove"
            )),
        }
    }
}

#[derive(Subcommand, Debug)]
pub enum WorkoutSets {
    Log {
        #[arg(value_parser=identifier)]
        id: String,
        #[arg(long)]
        actual_reps: u32,
        #[arg(long)]
        actual_weight: f64,
    },
    Skip {
        #[arg(value_parser=identifier)]
        id: String,
    },
    Unlog {
        #[arg(value_parser=identifier)]
        id: String,
    },
}
impl WorkoutSets {
    fn request(self, client: &ApiClient) -> Result<Value, CliError> {
        match self {
            Self::Log {
                id,
                actual_reps,
                actual_weight,
            } => client.put_json(
                &format!("/workout-sets/{id}/log"),
                &fields(json!({"actual_reps":actual_reps, "actual_weight":actual_weight}))?,
            ),
            Self::Skip { id } => client.put_json(&format!("/workout-sets/{id}/skip"), &json!({})),
            Self::Unlog { id } => client.put_json(&format!("/workout-sets/{id}/unlog"), &json!({})),
        }
    }
}
