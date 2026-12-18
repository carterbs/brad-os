//! Run TLC in isolated directories so concurrent checks never share state.
use sha2::{Digest, Sha256};
use std::{env, error::Error, fs, path::Path, process::Command};

const SHA256: &str = "936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88";

fn main() -> Result<(), Box<dyn Error>> {
    let jar = env::args_os()
        .nth(1)
        .ok_or("provide the path to tla2tools.jar")?;
    let bytes = fs::read(jar)?;
    if format!("{:x}", Sha256::digest(&bytes)) != SHA256 {
        return Err("unexpected TLA+ tool digest".into());
    }
    let temp = tempfile::tempdir()?;
    let jar = temp.path().join("tla2tools.jar");
    fs::write(&jar, bytes)?;
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../formal/factory");
    // Pin reachable counts to catch accidental weakening of Next or a vacuous Init.
    // The queue counts also match the independent Rust exploration.
    for (case, distinct) in [
        ("Queue0", 32),
        ("Queue1", 3744),
        ("Queue2", 13728),
        ("Delivery", 1888),
        ("Blind", 0),
    ] {
        let spec = if case == "Delivery" {
            "Delivery.tla"
        } else {
            "Queue.tla"
        };
        let config = format!("{case}.cfg");
        let dir = temp.path().join(case);
        fs::create_dir(&dir)?;
        for name in [spec, &config] {
            fs::copy(root.join(name), dir.join(name))?;
        }
        let output = Command::new("java")
            .current_dir(dir)
            .args(["-XX:+UseParallelGC", "-Xmx1g", "-cp"])
            .arg(&jar)
            .args([
                "tlc2.TLC", "-workers", "1", "-fp", "0", "-seed", "42", "-config", &config, spec,
            ])
            .output()?;
        let log = String::from_utf8(output.stdout)?;
        println!("--- {case} ---\n{log}");
        eprint!("{}", String::from_utf8_lossy(&output.stderr));
        let passed = if case == "Blind" {
            output.status.code() == Some(12)
                && log.contains("Invariant OneWorker is violated.")
                && log.contains("State 7:")
                && log.contains("\"Duplicate\"")
        } else {
            output.status.success()
                && log.contains("Model checking completed. No error has been found.")
                && log.contains(&format!(
                    ", {distinct} distinct states found, 0 states left on queue."
                ))
        };
        if !passed {
            return Err(format!("unexpected TLC result for {case}: {}", output.status).into());
        }
    }
    Ok(())
}
