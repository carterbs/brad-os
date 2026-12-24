use std::process::ExitCode;

fn main() -> ExitCode {
    match dev_cli::factory::promotion::cli::run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(reason) => {
            eprintln!("BradOS factory promotion held: {reason}");
            ExitCode::FAILURE
        }
    }
}
