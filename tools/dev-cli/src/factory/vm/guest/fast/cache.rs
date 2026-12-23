use super::*;
use std::collections::BTreeSet;
pub(super) fn files(cache: &Path) -> io::Result<BTreeSet<String>> {
    let mut entries = BTreeSet::new();
    for dir in fs::read_dir(cache.join("SwiftLint/0.65.1"))? {
        let dir = dir?;
        if !dir.file_type()?.is_dir() {
            continue;
        }
        for part in fs::read_dir(dir.path())? {
            let part = part?;
            if !part.file_type()?.is_file() || part.path().extension().is_none_or(|s| s != "plist")
            {
                continue;
            }
            let raw = output(
                cmd("plutil", &["-extract", "entries", "xml1", "-o", "-"]).arg(part.path()),
            )?;
            let xml = std::str::from_utf8(&raw).map_err(Error::other)?;
            for line in xml.lines() {
                let Some(key) = line
                    .trim()
                    .strip_prefix("<key>")
                    .and_then(|v| v.strip_suffix("</key>"))
                else {
                    continue;
                };
                if !key.ends_with(".swift") {
                    continue;
                }
                let relative = key
                    .strip_prefix("/private/tmp/qa/ios/BradOS/")
                    .or_else(|| key.strip_prefix("/tmp/qa/ios/BradOS/"))
                    .ok_or_else(|| Error::other("out-of-tree lint entry"))?;
                entries.insert(relative.to_string());
            }
        }
    }
    Ok(entries)
}

// Xcode grants recursive write access in the aggregate's own TEMP_DIR.
// Keep all three caches in the same freshly created Debug target directory.
pub(super) fn target_temp(project: &Path) -> io::Result<PathBuf> {
    let mut found = None;
    for config in ["Debug-iphonesimulator", "Debug"] {
        let path = project.join(config).join("FactorySwiftLint.build");
        if path.try_exists()? {
            require(
                found.is_none() && path.symlink_metadata()?.is_dir(),
                "ambiguous lint target directory",
            )?;
            found = Some(path);
        }
    }
    found.ok_or(Error::other("missing lint target directory"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reject_ambiguous_or_missing_lint_products() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        let path = root.join("Debug-iphonesimulator/FactorySwiftLint.build");
        assert!(target_temp(root).is_err());
        fs::create_dir_all(&path).unwrap();
        assert_eq!(target_temp(root).unwrap(), path);
        fs::create_dir_all(root.join("Debug/FactorySwiftLint.build")).unwrap();
        assert!(target_temp(root).is_err());
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn lint_cache_must_reference_only_guest_sources() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        let dir = root.join("SwiftLint/0.65.1/config");
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("ignore.txt"), "not a cache").unwrap();
        let file = dir.join("segment.plist");
        let write = |prefix: &str| {
            fs::write(
                &file,
                format!(
                    "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>entries</key><dict>\
                <key>{prefix}/BradOS/Input.swift</key><dict/>\
                <key>/tmp/qa/ios/BradOS/BradOS/Other.swift</key><dict/>\
                </dict></dict></plist>"
                ),
            )
            .unwrap();
        };
        write("/private/tmp/qa/ios/BradOS");
        assert_eq!(
            files(root).unwrap(),
            BTreeSet::from([
                "BradOS/Input.swift".to_string(),
                "BradOS/Other.swift".to_string()
            ])
        );
        write("/elsewhere");
        assert!(files(root).is_err());
    }
}
