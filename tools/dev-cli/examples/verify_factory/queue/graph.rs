//! Read TLC's actual Queue.tla state graph. No copy of the Next relation here.
use super::*;
use std::{fs, process};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct View {
    pub offline: bool,
    pub approval: [&'static str; 2],
    pub phase: [&'static str; 3],
    pub provider: [&'static str; 3],
    pub slot: [u32; 3],
    pub generation: [usize; 3],
    pub prerequisite: usize,
}

pub struct Graph {
    pub init: View,
    pub edges: HashMap<View, Vec<View>>,
}

fn parse(label: &str) -> Result<View, String> {
    let mut node = View::default();
    let mut fields = 0;
    for line in label.split(r"\n") {
        let (key, body) = line.split_once(" = ").ok_or("bad node label")?;
        let values: Vec<_> = body
            .split(|c: char| !c.is_ascii_alphanumeric())
            .filter(|s| !s.is_empty() && !TASKS.contains(s))
            .collect();
        let number = |i: usize| values[i].parse::<usize>().unwrap();
        let word = |i: usize| {
            [
                "Absent",
                "Agreed",
                "Planned",
                "Cancelled",
                "Waiting",
                "Pending",
                "Sent",
                "Confirmed",
                "Done",
                "None",
                "Running",
                "Exited",
            ]
            .into_iter()
            .find(|&s| s == values[i])
            .expect("unexpected TLC value")
        };
        match key.split_whitespace().last() {
            Some("offline") => node.offline = values[0] == "TRUE",
            Some("approval") => node.approval = std::array::from_fn(word),
            Some("phase") => node.phase = std::array::from_fn(word),
            Some("provider") => node.provider = std::array::from_fn(word),
            Some("slot") => node.slot = std::array::from_fn(|i| number(i) as u32),
            Some("generation") => node.generation = std::array::from_fn(number),
            Some("prerequisite") => node.prerequisite = number(0),
            _ => return Err(format!("unrecognized TLC variable {key}")),
        }
        fields += 1;
    }
    if fields != 7 {
        return Err("incomplete Queue projection".into());
    }
    Ok(node)
}

pub fn load(root: &Path, jar: &Path, capacity: u32) -> Result<Graph, Box<dyn Error>> {
    let dir = tempfile::tempdir()?;
    let cfg = format!("Queue{capacity}.cfg");
    for name in ["Queue.tla", &cfg] {
        fs::copy(root.join(name), dir.path().join(name))?;
    }
    let java_temp = dir.path().join("java-tmp");
    fs::create_dir(&java_temp)?;
    let result = process::Command::new("java")
        .current_dir(dir.path())
        .arg(format!("-Djava.io.tmpdir={}", java_temp.display()))
        .args(["-XX:+UseParallelGC", "-Xmx1g", "-cp"])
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
            "-config",
            &cfg,
            "Queue.tla",
        ])
        .output()?;
    if !result.status.success() {
        return Err(format!(
            "TLC queue export failed: {} {}",
            String::from_utf8_lossy(&result.stdout),
            String::from_utf8_lossy(&result.stderr)
        )
        .into());
    }
    let mut nodes = HashMap::new();
    let mut arcs = Vec::new();
    let mut init = None;
    for line in fs::read_to_string(dir.path().join("graph.dot"))?.lines() {
        let Some((id, label)) = line.split_once(" [label=\"") else {
            continue;
        };
        if let Some((a, b)) = id.split_once(" -> ") {
            arcs.push((a.parse::<i64>()?, b.parse::<i64>()?));
        } else {
            let node = parse(label)?;
            if line.contains("style = filled") {
                init = Some(node);
            }
            nodes.insert(id.parse::<i64>()?, node);
        }
    }
    let mut edges = HashMap::<View, Vec<View>>::new();
    for (a, b) in arcs {
        let dest = nodes[&b];
        let out = edges.entry(nodes[&a]).or_default();
        if !out.contains(&dest) {
            out.push(dest);
        }
    }
    if edges.len() != nodes.len() || edges.len() != [32, 3744, 13728][capacity as usize] {
        return Err("incomplete or non-injective TLC graph".into());
    }
    Ok(Graph {
        init: init.ok_or("missing initial state")?,
        edges,
    })
}
