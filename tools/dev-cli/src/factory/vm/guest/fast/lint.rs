//! Run the pinned linter once per original target, with sandboxed inputs.
//! This includes the Core sources compiled directly into the Watch app.
use super::*;
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};

const BINARY:&str="SourcePackages/artifacts/swiftlintplugins/SwiftLintBinary/SwiftLintBinary.artifactbundle/macos/swiftlint";
const DIGEST: &str = "52112ece2dfa99c2442a1367f9a365d43784714cf224c3675bf8bc2f18ebd7c8";
const PROJECT: &str = "ios/BradOS";
const TARGETS: [&str; 3] = ["BradOS", "BradOSWidget", "BradOSWatch"];
const LINT: &str = "FactorySwiftLint";
type Inputs = BTreeMap<String, BTreeSet<String>>;

fn sources(root: &Path, relative: &str, paths: &mut BTreeSet<String>) -> io::Result<()> {
    let path = root.join(relative);
    let kind = path.symlink_metadata()?.file_type();
    if kind.is_dir() {
        for e in fs::read_dir(path)? {
            let name = e?
                .file_name()
                .into_string()
                .map_err(|_| Error::other("invalid source name"))?;
            if !name.starts_with('.') && !name.ends_with(".xcassets") {
                sources(root, &format!("{relative}/{name}"), paths)?;
            }
        }
    } else {
        require(kind.is_file(), "expected regular Swift inputs")?;
        if relative.ends_with(".swift") {
            require(
                !relative.contains(['$', '\n', '\r', '&', '<', '>']),
                "unsupported build input name",
            )?;
            paths.insert(relative.to_owned());
        }
    }
    Ok(())
}

fn lists(root: &Path) -> io::Result<Inputs> {
    let mut result = Inputs::new();
    for target in TARGETS {
        let paths = result.entry(target.into()).or_default();
        sources(root, target, paths)?;
        if target == "BradOSWatch" {
            for name in ["RestTimerState", "WorkoutElapsedState"] {
                sources(
                    root,
                    &format!("BradOSCore/Sources/BradOSCore/Services/{name}.swift"),
                    paths,
                )?;
            }
        }
        require(!paths.is_empty(), "no SwiftLint inputs")?;
    }
    Ok(result)
}

// Keep generated accessors for other catalogs or code using typed assets.
fn symbols(root: &Path, phone: &BTreeSet<String>) -> io::Result<bool> {
    let known = [
        "AccentColor.colorset",
        "AppIcon.appiconset",
        "Contents.json",
        "LaunchBackground.colorset",
    ];
    for entry in fs::read_dir(root.join("BradOS/Assets.xcassets"))? {
        if !known.contains(&entry?.file_name().to_string_lossy().as_ref()) {
            return Ok(true);
        }
    }
    for file in phone {
        let text = fs::read_to_string(root.join(file))?;
        if [
            ".launchBackground",
            ".accentColor",
            ".appIcon",
            "ImageResource",
            "ColorResource",
            "ResourceBundleClass",
            "GeneratedAssetSymbols",
        ]
        .iter()
        .any(|s| text.contains(s))
        {
            return Ok(true);
        }
    }
    Ok(false)
}

fn script(name: &str, files: &BTreeSet<String>) -> Value {
    let mut inputs = vec![
        format!("$(SRCROOT)/../../{BINARY}"),
        "$(SRCROOT)/.swiftlint.yml".to_owned(),
    ];
    let mut body = r#"set -eu
export BUILD_WORKSPACE_DIRECTORY="$SRCROOT"
/bin/mkdir -p "$SCRIPT_OUTPUT_FILE_0"
exec "$SCRIPT_INPUT_FILE_0" lint --quiet --force-exclude --cache-path "$SCRIPT_OUTPUT_FILE_0""#
        .to_owned();
    // Never splice worker-supplied file names into shell source.
    for path in files {
        body.push_str(&format!(" \"$SCRIPT_INPUT_FILE_{}\"", inputs.len()));
        inputs.push(format!("$(SRCROOT)/{path}"));
    }
    json!({"name":format!("SwiftLint {name}"),"basedOnDependencyAnalysis":false,"showEnvVars":false,
        "inputFiles":inputs,"outputFiles":[format!("$(TEMP_DIR)/{LINT}-{name}")],"script":body})
}

pub(super) fn install(project: &mut Value) -> io::Result<bool> {
    let tool = Path::new(BINARY);
    require(
        tool.symlink_metadata()?.is_file() && hex(&fs::read(tool)?) == DIGEST,
        "unrecognized pinned SwiftLint binary",
    )?;
    let files = lists(Path::new(PROJECT))?;
    let mut scripts = Vec::new();
    for name in TARGETS {
        let plugins = project["targets"][name]
            .as_object_mut()
            .and_then(|t| t.remove("buildToolPlugins"));
        require(
            plugins
                == Some(
                    json!([{"plugin":"SwiftLintBuildToolPlugin","package":"SwiftLintPlugins"}]),
                ),
            "unexpected lint phase",
        )?;
        scripts.push(script(name, &files[name]));
    }
    project["schemes"]["BradOS"]["build"]["targets"][LINT] = json!("all");
    project["aggregateTargets"][LINT] = json!({
        "settings":{"base":{"ENABLE_USER_SCRIPT_SANDBOXING":"YES","SDKROOT":"iphoneos","SUPPORTED_PLATFORMS":"iphonesimulator iphoneos"}},
        "buildScripts":scripts
    });
    symbols(Path::new(PROJECT), &files["BradOS"])
}

pub(super) fn verify() -> io::Result<()> {
    let dir = cache::target_temp(Path::new("dd/Build/Intermediates.noindex/BradOS.build"))?;
    for (name, expected) in lists(Path::new(PROJECT))? {
        let path = dir.join(format!("{LINT}-{name}"));
        require(
            path.symlink_metadata()?.is_dir() && cache::files(&path)? == expected,
            "incomplete SwiftLint coverage",
        )?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn collects_new_and_shared_files_and_avoids_shell_interpolation() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        for name in TARGETS {
            fs::create_dir_all(root.join(name)).unwrap();
            fs::write(root.join(format!("{name}/an 'odd' name.swift")), "").unwrap();
        }
        let shared = root.join("BradOSCore/Sources/BradOSCore/Services");
        fs::create_dir_all(&shared).unwrap();
        for name in ["RestTimerState", "WorkoutElapsedState"] {
            fs::write(shared.join(format!("{name}.swift")), "").unwrap();
        }
        let catalog = root.join("BradOS/Assets.xcassets");
        fs::create_dir(&catalog).unwrap();
        let files = lists(root).unwrap();
        assert_eq!(files["BradOSWatch"].len(), 3);
        let script = script("BradOS", &files["BradOS"]);
        assert_eq!(
            script["inputFiles"][2],
            "$(SRCROOT)/BradOS/an 'odd' name.swift"
        );
        assert!(!script["script"].as_str().unwrap().contains("odd"));
        assert!(!symbols(root, &files["BradOS"]).unwrap());
        fs::write(root.join("BradOS/an 'odd' name.swift"), "ColorResource").unwrap();
        assert!(symbols(root, &files["BradOS"]).unwrap());
        fs::write(root.join("BradOS/$(CONFIGURATION).swift"), "").unwrap();
        assert!(lists(root).is_err());
    }
}
