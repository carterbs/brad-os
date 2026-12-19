use dev_cli::cloud_preflight;
use dev_cli::doctor::{probe_tool, ProbeResult};

fn main() {
    let code =
        match cloud_preflight::report(&mut std::io::stdout(), |tool| match probe_tool(tool) {
            ProbeResult::Version(version) => Some(version),
            ProbeResult::Missing | ProbeResult::Installed => None,
        }) {
            Ok(code) => code,
            Err(error) => {
                eprintln!("{error}");
                1
            }
        };
    std::process::exit(code);
}
