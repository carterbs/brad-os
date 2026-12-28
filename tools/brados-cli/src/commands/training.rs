use crate::cli::TrainingAction;
use crate::client::{extract_data, ApiClient};
use crate::error::CliError;
use crate::output::print_success;

pub fn run(client: &ApiClient, action: TrainingAction) -> Result<(), CliError> {
    let path = match action {
        TrainingAction::Consistency => "/training/consistency".to_owned(),
        TrainingAction::Calendar { from, to } => {
            for date in [&from, &to] {
                if date.len() != 10
                    || !date.bytes().enumerate().all(|(i, b)| {
                        if i == 4 || i == 7 {
                            b == b'-'
                        } else {
                            b.is_ascii_digit()
                        }
                    })
                {
                    return Err(CliError::Api {
                        code: "INVALID_DATE".into(),
                        message: "Use YYYY-MM-DD dates".into(),
                    });
                }
            }
            format!("/training/calendar?from={from}&to={to}")
        }
    };
    let data: serde_json::Value = extract_data(client.get(&path)?)?;
    print_success(&data);
    Ok(())
}
