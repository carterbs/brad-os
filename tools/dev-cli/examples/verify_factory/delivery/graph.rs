//! Read the actual machine explored by the pinned TLC. No Rust reimplementation
//! of the TLA+ action guards. State IDs are opaque signed fingerprints.
use super::{Result, State};
use std::{collections::BTreeMap, fs, path::Path, process::Command};

pub type Graph = BTreeMap<State, Vec<(String, State)>>;

fn parse(label: &str) -> Result<State> {
    let compact = label.replace("\\n", "").replace(' ', "");
    let fields = compact
        .split(r"/\\")
        .filter_map(|s| s.split_once('='))
        .collect::<BTreeMap<_, _>>();
    if fields.len() != 10 {
        return Err("unexpected TLC state format".into());
    }
    // With two issues and two patches every numeric atom is a single digit.
    let nums = |s: &str| {
        s.chars()
            .filter_map(|c| c.to_digit(10))
            .map(u64::from)
            .collect::<Vec<_>>()
    };
    let (a, b) = fields["refs"]
        .split_once(">>,<<")
        .ok_or("missing issue refs")?;
    let mut state = State {
        refs: [nums(a), nums(b)],
        ..Default::default()
    };
    for (key, value) in fields {
        let n = nums(value);
        match key {
            "refs" => {}
            "agreed" => state.agreed = n,
            "evidence" => state.evidence = n.try_into().map_err(|_| "malformed evidence")?,
            "main" => state.main = n,
            "confirmed" => state.confirmed = n[0],
            "frozen" => state.frozen = n[0],
            "access" => state.access = n,
            "tested" => state.tested = n,
            "uploaded" => state.uploaded = n,
            "notices" => state.notices = n,
            _ => return Err(format!("unknown state field {key}").into()),
        }
    }
    Ok(state)
}

pub fn load(root: &Path, jar: &Path) -> Result<Graph> {
    let dir = tempfile::tempdir()?;
    for file in ["Delivery.tla", "Delivery.cfg"] {
        fs::copy(root.join(file), dir.path().join(file))?;
    }
    let java_temp = dir.path().join("java-tmp");
    fs::create_dir(&java_temp)?;
    let out = Command::new("java")
        .current_dir(dir.path())
        .arg(format!("-Djava.io.tmpdir={}", java_temp.display()))
        .args(["-XX:+UseParallelGC", "-Xmx512m", "-cp"])
        .arg(jar.canonicalize()?)
        .args([
            "tlc2.TLC",
            "-workers",
            "1",
            "-fp",
            "0",
            "-seed",
            "42",
            "-dump",
            "dot,actionlabels",
            "graph.dot",
            "Delivery",
        ])
        .output()?;
    if !out.status.success() {
        return Err(format!(
            "TLC graph failed: {} {}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        )
        .into());
    }
    let dot = fs::read_to_string(dir.path().join("graph.dot"))?;
    let mut nodes = BTreeMap::new();
    let mut edges = BTreeMap::<i64, Vec<(&str, i64)>>::new();
    for line in dot.lines() {
        let Some((ids, label)) = line.split_once(" [label=\"") else {
            continue;
        };
        let label = label.split_once('"').ok_or("missing label")?.0;
        if let Some((a, b)) = ids.split_once(" -> ") {
            if a != b {
                edges
                    .entry(a.parse()?)
                    .or_default()
                    .push((label, b.parse()?));
            }
        } else {
            let state = parse(label)?;
            if line.contains("style = filled") && state != State::default() {
                return Err("unexpected initial delivery state".into());
            }
            nodes.insert(ids.parse::<i64>()?, state);
        }
    }
    let mut graph = Graph::new();
    for (&id, state) in &nodes {
        let mut successors = vec![];
        for &(name, mut dest) in edges.get(&id).into_iter().flatten() {
            let target = &nodes[&dest];
            // Production commits two pairs of actions atomically. Require the
            // intermediate TLC edge rather than fabricating the final state.
            let combined = match name {
                "Confirm"
                    if target.confirmed == 2 && target.notices.is_empty() && target.frozen == 0 =>
                {
                    Some("Freeze")
                }
                "TesterAccess" => Some("Available"),
                _ => None,
            };
            if let Some(next) = combined {
                dest = edges[&dest]
                    .iter()
                    .find(|(n, _)| *n == next)
                    .ok_or("missing atomic TLC step")?
                    .1;
            }
            successors.push((name.to_string(), nodes[&dest].clone()));
        }
        if graph.insert(state.clone(), successors).is_some() {
            return Err("non-injective TLC parser".into());
        }
    }
    if graph.len() != 1888 {
        return Err(format!("expected 1888 delivery states, got {}", graph.len()).into());
    }
    Ok(graph)
}
