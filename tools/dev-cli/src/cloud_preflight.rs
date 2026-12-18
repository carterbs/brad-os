#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn node_requires_exact_major() {
        assert!(acceptable_node("22.24.0"));
        assert!(!acceptable_node("24.2.0"));
        assert!(!acceptable_node("unknown"));
    }

    #[test]
    fn reports_native_checks_as_pending_and_disposable_commands() {
        let mut output = Vec::new();
        let code = report(&mut output, |_| Some("22.24.0".into())).unwrap();
        let text = String::from_utf8(output).unwrap();
        assert_eq!(code, 0);
        assert!(text.contains("PENDING Mac"));
        assert!(text.contains("npm run validate"));
        assert!(text
            .contains("BRAD_IT_EMULATOR_PROJECT=demo-brad-os npm run test:integration:emulator"));
    }

    #[test]
    fn missing_tools_and_wrong_node_fail_preflight() {
        let mut output = Vec::new();
        let code = report(&mut output, |tool| {
            if tool == "node" {
                Some("24.2.0".into())
            } else {
                None
            }
        })
        .unwrap();
        assert_eq!(code, 1);
        let text = String::from_utf8(output).unwrap();
        assert!(text.contains("FAIL node"));
        assert!(text.contains("FAIL firebase"));
        assert!(text.contains("PENDING Mac"));
    }
}

use std::io::{self, Write};

use crate::doctor::major_from_version;

fn acceptable_node(version: &str) -> bool {
    major_from_version(version) == Some(22)
}

pub fn report<W: Write>(writer: &mut W, probe: impl Fn(&str) -> Option<String>) -> io::Result<i32> {
    let mut failed = false;
    writeln!(writer, "Cloud toolchain")?;
    for tool in ["node", "npm", "cargo", "java", "firebase"] {
        match probe(tool) {
            Some(version) if tool != "node" || acceptable_node(&version) => {
                writeln!(writer, "OK {tool} {version}")?;
            }
            version => {
                failed = true;
                writeln!(
                    writer,
                    "FAIL {tool} {}",
                    version
                        .as_deref()
                        .unwrap_or("missing or version unavailable")
                )?;
            }
        }
    }
    writeln!(writer, "Supported checks (run from the checkout root)")?;
    writeln!(writer, "npm run validate")?;
    writeln!(
        writer,
        "BRAD_IT_EMULATOR_PROJECT=demo-brad-os npm run test:integration:emulator"
    )?;
    writeln!(
        writer,
        "PENDING Mac: Xcode build, SwiftLint and simulator visual QA"
    )?;
    writeln!(
        writer,
        "Preflight reports prerequisites only. Run the checks to collect results."
    )?;
    Ok(i32::from(failed))
}
