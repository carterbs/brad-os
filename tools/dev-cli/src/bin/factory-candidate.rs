use std::process::ExitCode;
fn main() -> ExitCode {
    match dev_cli::factory::async_qa::shadow::run(&std::env::args().skip(1).collect::<Vec<_>>()) {
        Ok(status) => {
            println!("{status}");
            ExitCode::SUCCESS
        }
        Err(reason) => {
            eprintln!("Candidate observation stopped: {reason}");
            ExitCode::FAILURE
        }
    }
}
