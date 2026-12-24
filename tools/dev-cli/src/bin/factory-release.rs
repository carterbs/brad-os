use std::process::ExitCode;
fn main() -> ExitCode {
    match dev_cli::factory::promotion::tag::run(&std::env::args().skip(1).collect::<Vec<_>>()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("Internal TestFlight delivery stopped: {error}");
            ExitCode::FAILURE
        }
    }
}
