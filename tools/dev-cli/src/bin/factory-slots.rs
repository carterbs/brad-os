#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn six_and_qa() {
        let mut s = State::default();
        for n in 1..=5 {
            s.reserve(n, &format!("run{n}")).unwrap();
        }
        assert!(s.reserve(6, "run6").is_err());
        assert!(s.reserve(1, "other").is_err());
        s.qa(1, "run1").unwrap();
        assert!(s.reserve(6, "run6").is_err());
        assert!(s.release(1, "other").is_err());
        s.release(1, "run1").unwrap();
        s.reserve(6, "run6").unwrap();
    }

    #[test]
    fn ticks_and_plans() {
        let mut s = State::default();
        s.tick("a").unwrap();
        assert!(s.plan("a", "2026-12-17T09").is_err());
        assert!(s.tick("b").is_err());
        assert!(s.end_tick("b").is_err());
        s.plan("b", "2026-12-17T08").unwrap();
        assert!(s.plan("a", "2026-12-17T08").is_err());
        assert!(s.plan("a", "2026-12-17T08").is_err());
        s.end_tick("a").unwrap();
        s.tick("b").unwrap();
        assert!(s.plan("b", "2026-12-17T08").is_err());
        s.plan("b", "2026-12-17T13").unwrap();
    }
}

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::env;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};

type Result<T> = std::result::Result<T, String>;
const CAPACITY: usize = 5;

#[derive(Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct State {
    slots: BTreeMap<u64, Lease>,
    tick: Option<String>,
    plans: BTreeMap<String, String>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Lease {
    token: String,
    phase: Phase,
}

#[derive(Serialize, Deserialize, PartialEq, Debug)]
#[serde(rename_all = "lowercase")]
enum Phase {
    Work,
    Qa,
}

fn token_valid(token: &str) -> Result<()> {
    if token.is_empty()
        || token.len() > 128
        || !token
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"-_.".contains(&c))
    {
        return Err(
            "token must contain 1–128 ASCII letters, digits, dots, underscores or hyphens".into(),
        );
    }
    Ok(())
}

impl State {
    fn reserve(&mut self, issue: u64, token: &str) -> Result<()> {
        token_valid(token)?;
        if issue == 0 || self.slots.contains_key(&issue) {
            return Err("invalid or already reserved issue".into());
        }
        if self.slots.values().any(|lease| lease.token == token) {
            return Err("run token already reserved".into());
        }
        if self.slots.len() >= CAPACITY {
            return Err("all five slots occupied".into());
        }
        self.slots.insert(
            issue,
            Lease {
                token: token.into(),
                phase: Phase::Work,
            },
        );
        Ok(())
    }

    fn owned(&mut self, issue: u64, token: &str) -> Result<&mut Lease> {
        self.slots
            .get_mut(&issue)
            .filter(|lease| lease.token == token)
            .ok_or_else(|| "issue and token do not match a reservation".into())
    }

    fn qa(&mut self, issue: u64, token: &str) -> Result<()> {
        self.owned(issue, token)?.phase = Phase::Qa;
        Ok(())
    }

    fn release(&mut self, issue: u64, token: &str) -> Result<()> {
        self.owned(issue, token)?;
        self.slots.remove(&issue);
        Ok(())
    }

    fn tick(&mut self, token: &str) -> Result<()> {
        token_valid(token)?;
        if self.tick.is_some() {
            return Err("coordinator tick already held".into());
        }
        self.tick = Some(token.into());
        Ok(())
    }

    fn end_tick(&mut self, token: &str) -> Result<()> {
        self.require_tick(token)?;
        self.tick = None;
        Ok(())
    }

    fn require_tick(&self, token: &str) -> Result<()> {
        if self.tick.as_deref() != Some(token) {
            return Err("coordinator token does not match".into());
        }
        Ok(())
    }

    fn plan(&mut self, token: &str, slot: &str) -> Result<()> {
        token_valid(token)?;
        if !matches!(slot.get(11..), Some("08" | "13" | "18")) {
            return Err("outside planning hours".into());
        }
        if self.plans.contains_key(slot) {
            return Err("planning slot already claimed".into());
        }
        self.plans.insert(slot.into(), token.into());
        Ok(())
    }
}

struct Lock {
    _file: File,
}

impl Lock {
    fn acquire(dir: &Path) -> Result<Self> {
        fs::create_dir_all(dir).map_err(err)?;
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(dir.join("lock"))
            .map_err(err)?;
        file.lock().map_err(err)?;
        Ok(Self { _file: file })
    }
}

fn err(e: impl std::fmt::Display) -> String {
    e.to_string()
}

fn read_state(dir: &Path) -> Result<State> {
    match fs::read(dir.join("state.json")) {
        Ok(data) => serde_json::from_slice(&data).map_err(err),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(State::default()),
        Err(e) => Err(err(e)),
    }
}

fn save_state(dir: &Path, state: &State) -> Result<()> {
    let mut temp = tempfile::NamedTempFile::new_in(dir).map_err(err)?;
    serde_json::to_writer(&mut temp, state).map_err(err)?;
    temp.flush().map_err(err)?;
    temp.as_file().sync_all().map_err(err)?;
    temp.persist(dir.join("state.json")).map_err(err)?;
    File::open(dir).and_then(|f| f.sync_all()).map_err(err)
}

fn eastern_slot() -> Result<String> {
    let output = Command::new("date")
        .env("TZ", "America/New_York")
        .arg("+%Y-%m-%dT%H")
        .output()
        .map_err(err)?;
    if !output.status.success() {
        return Err("date failed".into());
    }
    String::from_utf8(output.stdout)
        .map(|s| s.trim().into())
        .map_err(err)
}

fn run(args: &[String]) -> Result<()> {
    let (dir, args) = if args.first().map(String::as_str) == Some("--state-dir") {
        if args.len() < 2 {
            return Err("missing state directory".into());
        }
        (PathBuf::from(&args[1]), &args[2..])
    } else {
        let home = env::var_os("HOME").ok_or("HOME is unset")?;
        (
            PathBuf::from(home).join(".local/state/brados-factory"),
            args,
        )
    };
    let words: Vec<&str> = args.iter().map(String::as_str).collect();
    if words == ["plan-slot"] {
        println!("{}", eastern_slot()?);
        return Ok(());
    }
    let _lock = Lock::acquire(&dir)?;
    let mut state = read_state(&dir)?;
    let mut claimed = None;
    match words.as_slice() {
        ["list"] => {
            println!("{}", serde_json::to_string_pretty(&state).map_err(err)?);
            return Ok(());
        }
        ["reserve", n, token] => state.reserve(n.parse().map_err(err)?, token)?,
        ["qa", n, token] => state.qa(n.parse().map_err(err)?, token)?,
        ["release", n, token] => state.release(n.parse().map_err(err)?, token)?,
        ["tick", token] => state.tick(token)?,
        ["end-tick", token] => state.end_tick(token)?,
        ["claim-plan", token] => {
            let slot = eastern_slot()?;
            state.plan(token, &slot)?;
            claimed = Some(slot);
        }
        _ => return Err("usage: factory-slots [--state-dir PATH] list | reserve ISSUE TOKEN | qa ISSUE TOKEN | release ISSUE TOKEN | tick TOKEN | end-tick TOKEN | plan-slot | claim-plan TOKEN".into()),
    }
    save_state(&dir, &state)?;
    if let Some(slot) = claimed {
        println!("{slot}");
    }
    Ok(())
}

fn main() -> ExitCode {
    match run(&env::args().skip(1).collect::<Vec<_>>()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("{e}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod io_tests {
    use super::*;

    fn invoke(dir: &Path, args: &[&str]) -> Result<()> {
        let mut argv = vec!["--state-dir".into(), dir.display().to_string()];
        argv.extend(args.iter().map(|s| s.to_string()));
        run(&argv)
    }

    #[test]
    fn concurrent_capacity_and_persistence() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().to_path_buf();
        let threads: Vec<_> = (1..=6)
            .map(|n| {
                let path = path.clone();
                std::thread::spawn(move || {
                    invoke(&path, &["reserve", &n.to_string(), &format!("r{n}")]).is_ok()
                })
            })
            .collect();
        assert_eq!(
            threads
                .into_iter()
                .map(|t| usize::from(t.join().unwrap()))
                .sum::<usize>(),
            5
        );
        assert_eq!(read_state(&path).unwrap().slots.len(), 5);
        invoke(&path, &["list"]).unwrap();
    }

    #[test]
    fn commands_and_fail_closed() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path();
        assert!(invoke(p, &["reserve", "0", "x"]).is_err());
        assert!(invoke(p, &["reserve", "1", "bad token"]).is_err());
        assert!(invoke(p, &["reserve", "bad", "x"]).is_err());
        invoke(p, &["reserve", "1", "x"]).unwrap();
        assert!(invoke(p, &["reserve", "2", "x"]).is_err());
        invoke(p, &["qa", "1", "x"]).unwrap();
        assert_eq!(read_state(p).unwrap().slots[&1].phase, Phase::Qa);
        invoke(p, &["release", "1", "x"]).unwrap();
        assert!(invoke(p, &["release", "1", "x"]).is_err());
        invoke(p, &["tick", "tick1"]).unwrap();
        assert!(invoke(p, &["tick", "tick2"]).is_err());
        invoke(p, &["end-tick", "tick1"]).unwrap();
        assert!(invoke(p, &["unknown"]).is_err());
        assert!(run(&["--state-dir".into()]).is_err());
        assert!(eastern_slot().unwrap().len() == 13);
        run(&["plan-slot".into()]).unwrap();
        assert!(invoke(p, &["claim-plan", "bad token"]).is_err());
        assert!(Lock::acquire(&p.join("state.json").join("bad")).is_err());
        fs::write(p.join("state.json"), b"invalid").unwrap();
        assert!(invoke(p, &["reserve", "1", "x"]).is_err());
    }
}
