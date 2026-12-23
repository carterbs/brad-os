use super::*;
pub(super) fn changed(dir: &Path, from: &str, to: &str) -> Result<BTreeSet<String>, String> {
    Ok(
        run(git(dir).args(["diff", "--no-renames", "--name-only", "-z", from, to]))?
            .split_terminator('\0')
            .map(str::to_owned)
            .collect(),
    )
}
pub(super) fn literal_only(dir: &Path, from: &str, to: &str) -> Result<(), String> {
    let read = |revision: &str| -> Result<String, String> {
        let result = git(dir)
            .args(["show", &format!("{revision}:{CARRY_CONTRACT}")])
            .output()
            .map_err(|e| e.to_string())?;
        require(result.status.success(), "missing contract blob")?;
        String::from_utf8(result.stdout).map_err(|_| "non-UTF8 contract blob".into())
    };
    let before = read(from)?;
    let after = read(to)?;
    let a: Vec<_> = before.split_inclusive('\n').collect();
    let b: Vec<_> = after.split_inclusive('\n').collect();
    require(
        a.len() == b.len()
            && a.iter().zip(&b).filter(|(x, y)| x != y).count() == 1
            && a.iter().zip(&b).filter(|(x, y)| x != y).all(|(x, y)| {
                x.ends_with('\n') == y.ends_with('\n')
                    && [x, y].iter().all(|line| {
                        line.strip_suffix('\n')
                            .unwrap_or(line)
                            .strip_prefix("Revision == \"")
                            .and_then(|v| v.strip_suffix('\"'))
                            .is_some_and(|v| valid_hex(v, 64))
                    })
            }),
        "not a single Revision literal",
    )
}

// check_resolution has already compared against the reconstructed conflict tree.
// Inherited files must come from that merge, never from the worker's edit set.
pub(super) fn carried_tree(
    dir: &Path,
    original: &Request,
    r: &Request,
    x: &Resolution,
) -> Result<(), String> {
    let meta = run(git(dir).args(["show", "-s", "--format=%T %P", &x.tip]))?;
    require(
        meta.trim() == format!("{} {}", original.tree, original.candidate)
            && r.head == original.candidate
            && exact_merge_base(dir, &x.tip, &r.base)? == original.base,
        "changed evidence parent, tree or protected ancestry",
    )?;
    require(
        changed(dir, &original.base, &original.candidate)? == changed(dir, &r.base, &r.candidate)?,
        "changed inherited scope",
    )?;
    for revision in [&r.base, &r.candidate] {
        let row = run(git(dir).args(["ls-tree", revision, "--", CARRY_CONTRACT]))?;
        require(row.starts_with("100644 blob "), "unexpected contract mode")?;
    }
    literal_only(dir, &r.base, &r.candidate)
}
