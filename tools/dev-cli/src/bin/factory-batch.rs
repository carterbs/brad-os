#[cfg(test)]
mod tests {
    use super::*;
    fn input(n: u64) -> Input {
        Input {
            boundary: format!("{:040x}", 100),
            frozen: format!("{:040x}", 100 + n.min(10)),
            records: (1..=n)
                .map(|i| Record {
                    sha: format!("{:040x}", 100 + i),
                    pr: i,
                    issue: i,
                    dependencies: if i > 1 { vec![i - 1] } else { vec![] },
                })
                .collect(),
            failed: vec![],
        }
    }
    #[test]
    fn batch_sizes_and_dependencies() {
        for n in [9, 10, 11] {
            let mut data = input(n);
            let result = select(&data).unwrap();
            assert_eq!(result.selected.len(), n.min(10) as usize);
            data.failed = vec![3];
            let result = select(&data).unwrap();
            assert_eq!(result.evicted.len(), (n - 2) as usize);
            assert_eq!(result.survivors.len(), 2);
        }
    }
    #[test]
    fn validates_identity_and_dependencies() {
        let mut data = input(10);
        assert!(select(&data).unwrap().ready);
        data.records[0].sha = "A".repeat(40);
        assert!(select(&data).is_err());
        let mut data = input(10);
        data.records[0].sha = data.boundary.clone();
        assert!(select(&data).is_err());
        let mut data = input(10);
        data.records[0].pr = 0;
        assert!(select(&data).is_err());
        let mut data = input(10);
        data.records[0].issue = 0;
        assert!(select(&data).is_err());
        for dependencies in [vec![0], vec![1], vec![99, 99]] {
            let mut data = input(10);
            data.records[0].dependencies = dependencies;
            assert!(select(&data).is_err());
        }
        let mut data = input(10);
        data.failed = vec![1, 1];
        assert!(select(&data).is_err());
        let mut data = input(11);
        data.frozen = data.records[10].sha.clone();
        assert!(select(&data).is_err());
        assert!(!select(&input(9)).unwrap().ready);
        assert!(select(&input(0)).unwrap().selected.is_empty());
    }
    #[test]
    fn rejects_unsafe() {
        let mut data = input(2);
        data.records[1].pr = 1;
        assert!(select(&data).is_err());
        let mut data = input(2);
        data.records[0].dependencies = vec![2];
        assert!(select(&data).is_err());
        let mut data = input(2);
        data.failed = vec![9];
        assert!(select(&data).is_err());
        let mut data = input(2);
        data.frozen = "bad".into();
        assert!(select(&data).is_err());
    }
}

use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::error::Error;
use std::io::Read;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Input {
    boundary: String,
    frozen: String,
    records: Vec<Record>,
    failed: Vec<u64>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Record {
    sha: String,
    pr: u64,
    issue: u64,
    dependencies: Vec<u64>,
}

#[derive(Serialize)]
struct Selection<'a> {
    ready: bool,
    boundary: &'a str,
    frozen: &'a str,
    selected: Vec<&'a Record>,
    evicted: Vec<&'a Record>,
    survivors: Vec<&'a Record>,
}

fn valid_sha(sha: &str) -> bool {
    sha.len() == 40
        && sha
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

fn select(input: &Input) -> Result<Selection<'_>, &'static str> {
    if !valid_sha(&input.boundary) || !valid_sha(&input.frozen) {
        return Err("expected full lowercase commit SHAs");
    }
    let mut shas = HashSet::from([input.boundary.as_str()]);
    let mut prs = HashSet::new();
    let mut issues = HashSet::new();
    for record in &input.records {
        if !valid_sha(&record.sha)
            || !shas.insert(record.sha.as_str())
            || record.pr == 0
            || !prs.insert(record.pr)
            || record.issue == 0
            || !issues.insert(record.issue)
        {
            return Err("invalid or duplicate record identity");
        }
        let mut dependencies = HashSet::new();
        for dependency in &record.dependencies {
            if *dependency == 0 || *dependency == record.issue || !dependencies.insert(*dependency)
            {
                return Err("invalid or duplicate dependency");
            }
        }
    }
    if input
        .records
        .iter()
        .take(10)
        .last()
        .map_or(input.boundary.as_str(), |r| r.sha.as_str())
        != input.frozen
    {
        return Err("frozen SHA must match tenth record, or last available record");
    }
    let mut seen = HashSet::new();
    for record in &input.records {
        if record
            .dependencies
            .iter()
            .any(|d| issues.contains(d) && !seen.contains(d))
        {
            return Err("dependency must precede dependent");
        }
        seen.insert(record.issue);
    }
    let mut rejected = HashSet::new();
    for issue in &input.failed {
        if !issues.contains(issue) || !rejected.insert(*issue) {
            return Err("unknown or duplicate failed issue");
        }
    }
    let selected: Vec<_> = input.records.iter().take(10).collect();
    let mut evicted = Vec::new();
    for record in &input.records {
        if rejected.contains(&record.issue)
            || record.dependencies.iter().any(|d| rejected.contains(d))
        {
            rejected.insert(record.issue);
            evicted.push(record);
        }
    }
    let survivors = selected
        .iter()
        .copied()
        .filter(|r| !rejected.contains(&r.issue))
        .collect();
    Ok(Selection {
        ready: selected.len() == 10,
        boundary: &input.boundary,
        frozen: &input.frozen,
        selected,
        evicted,
        survivors,
    })
}

fn run(args: &[std::ffi::OsString], stdin: &mut impl Read) -> Result<String, Box<dyn Error>> {
    if args.len() != 1 {
        return Err("usage: factory-batch INPUT.json (or - for stdin)".into());
    }
    let mut json = String::new();
    if args[0] == "-" {
        stdin.read_to_string(&mut json)?;
    } else {
        json = std::fs::read_to_string(&args[0])?;
    }
    let input: Input = serde_json::from_str(&json)?;
    let selection = select(&input)?;
    Ok(serde_json::to_string_pretty(&selection)?)
}

fn main() {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    match run(&args, &mut std::io::stdin()) {
        Ok(output) => println!("{output}"),
        Err(error) => {
            eprintln!("factory-batch: {error}");
            std::process::exit(1);
        }
    }
}

#[cfg(test)]
mod cli_tests {
    use super::run;
    use std::ffi::OsString;

    #[test]
    fn reads_files_and_stdin_and_rejects_bad_input() {
        let sha = "a".repeat(40);
        let json = format!(r#"{{"boundary":"{sha}","frozen":"{sha}","records":[],"failed":[]}}"#);
        let output = run(&[OsString::from("-")], &mut json.as_bytes()).unwrap();
        assert!(output.contains("\"ready\": false"));
        let file = tempfile::NamedTempFile::new().unwrap();
        std::fs::write(file.path(), &json).unwrap();
        assert!(run(&[file.path().as_os_str().to_owned()], &mut &b""[..]).is_ok());
        assert!(run(&[], &mut &b""[..]).is_err());
        assert!(run(&[OsString::from("-")], &mut &b"invalid"[..]).is_err());
        assert!(run(
            &[OsString::from("/nonexistent-factory-batch-input")],
            &mut &b""[..]
        )
        .is_err());
    }
}

#[cfg(test)]
mod git_tests {
    use super::{select, Input, Record};
    use std::path::Path;
    use std::process::Command;

    fn git(dir: &Path, args: &[&str]) -> String {
        let output = Command::new("git")
            .env_remove("GIT_DIR")
            .env_remove("GIT_WORK_TREE")
            .env_remove("GIT_INDEX_FILE")
            .current_dir(dir)
            .args(args)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8(output.stdout).unwrap()
    }

    fn claim(dir: &Path, sha: &str, reference: &str) -> bool {
        let lease = format!("--force-with-lease={reference}:");
        let spec = format!("{sha}:{reference}");
        git(dir, &["push", "--porcelain", &lease, "origin", &spec])
            .lines()
            .any(|line| line.starts_with("*\t") && line.contains(reference))
    }

    #[test]
    fn replay_requests_and_gate_promotion() {
        let temp = tempfile::tempdir().unwrap();
        let remote = temp.path().join("remote");
        let local = temp.path().join("local");
        std::fs::create_dir(&remote).unwrap();
        std::fs::create_dir(&local).unwrap();
        git(&remote, &["init", "--bare"]);
        git(&local, &["init"]);
        git(&local, &["config", "user.email", "test@example.invalid"]);
        git(&local, &["config", "user.name", "Test"]);
        git(&local, &["config", "commit.gpgsign", "false"]);
        git(&local, &["commit", "--allow-empty", "-m", "boundary"]);
        let boundary = git(&local, &["rev-parse", "HEAD"]).trim().to_owned();
        let mut records = Vec::new();
        git(
            &local,
            &["remote", "add", "origin", remote.to_str().unwrap()],
        );
        let mut last = String::new();
        for i in 0..10 {
            git(
                &local,
                &["commit", "--allow-empty", "-m", &format!("change {i}")],
            );
            last = git(&local, &["rev-parse", "HEAD"]).trim().to_owned();
            records.push(Record {
                sha: last.clone(),
                pr: i + 1,
                issue: i + 1,
                dependencies: vec![],
            });
        }
        let mut input = Input {
            boundary,
            frozen: last.clone(),
            records,
            failed: vec![],
        };
        let tenth = input.records.pop().unwrap();
        input.frozen = input.records.last().unwrap().sha.clone();
        assert!(!select(&input).unwrap().ready);
        input.records.push(tenth);
        input.frozen = last.clone();
        assert!(select(&input).unwrap().ready);
        let reference = format!("refs/heads/factory/qa-request/{last}");
        assert!(claim(&local, &last, &reference));
        assert!(!claim(&local, &last, &reference));
        assert_eq!(
            git(
                &local,
                &["ls-remote", "origin", "refs/heads/factory/qa-request/*"]
            )
            .lines()
            .count(),
            1
        );
        // No Mac execution claim exists while the runner is unavailable.
        let execution = format!("refs/heads/factory/qa-execution/{last}");
        assert!(git(&local, &["ls-remote", "origin", &execution]).is_empty());
        assert!(claim(&local, &last, &execution));
        assert!(!claim(&local, &last, &execution));
        let promote = |smoke_passed: bool| {
            if smoke_passed {
                git(
                    &local,
                    &[
                        "push",
                        "--atomic",
                        "origin",
                        &format!("{last}:refs/heads/main"),
                    ],
                );
            }
        };
        promote(false);
        assert!(git(&local, &["ls-remote", "origin", "refs/heads/main"]).is_empty());
        promote(true);
        assert!(git(&local, &["ls-remote", "origin", "refs/heads/main"]).starts_with(&last));
    }
}
