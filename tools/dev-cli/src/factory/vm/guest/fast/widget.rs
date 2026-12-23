//! Keep the Watch as a full prerequisite. The app may compile alongside
//! the widget, but its signed copy must precede signing of the app.
//! The anchors below apply only to the pinned XcodeGen project layout.
use super::*;

const PBX: &str = "ios/BradOS/BradOS.xcodeproj/project.pbxproj";
const SCHEME: &str = "ios/BradOS/BradOS.xcodeproj/xcshareddata/xcschemes/BradOS.xcscheme";
const EDGE: &str = "\t\t\t\t81FDB819AD4B8B0A82D92F45 /* PBXTargetDependency */,\n";
const COPY: &str = "\t\t\t\t383E944A18A5B17710BBFB5F /* Embed Foundation Extensions */,\n";
const BEFORE: &str = "\t\t\t\t64B1F0859919B5DCFB424351 /* Verify Widget Signature */,\n";
const START: &str = "/* Begin PBXShellScriptBuildPhase section */\n";
const SETTING: &str = "\t\t\t\tPRODUCT_NAME = \"Brad OS\";\n";
const SANDBOX: &str = "\t\t\t\tENABLE_USER_SCRIPT_SANDBOXING = YES;\n\t\t\t\tEAGER_COMPILATION_ALLOW_SCRIPTS = YES;\n\t\t\t\tFUSE_BUILD_SCRIPT_PHASES = NO;\n";
const PHASE: &str = r#"		64B1F0859919B5DCFB424351 /* Verify Widget Signature */ = {
			isa = PBXShellScriptBuildPhase;
			buildActionMask = 2147483647;
			files = ();
			inputPaths = (
				"$(BUILT_PRODUCTS_DIR)/BradOSWidget.appex/_CodeSignature",
			);
			name = "Verify Widget Signature";
			outputPaths = (
				"$(TEMP_DIR)/WidgetSigned.stamp",
			);
			runOnlyForDeploymentPostprocessing = 0;
			shellPath = /bin/sh;
			shellScript = "set -eu\ntest -d \"$SCRIPT_INPUT_FILE_0\"\n: > \"$SCRIPT_OUTPUT_FILE_0\"\n";
			showEnvVarsInLog = 0;
		};
"#;

fn remove_block(text: &mut String, start: &str, witness: &str) -> io::Result<()> {
    let i = text
        .find(start)
        .ok_or(Error::other("missing widget edge"))?;
    let j = i
        + text[i..]
            .find("\n\t\t};\n")
            .ok_or(Error::other("missing edge end"))?
        + 6;
    require(text[i..j].contains(witness), "unexpected dependency block")?;
    text.replace_range(i..j, "");
    Ok(())
}

fn rewrite(pbx: &str, scheme: &str) -> io::Result<(String, String)> {
    require(
        pbx.matches("com.apple.product-type.objfile").count() == 13
            && pbx.matches("isa = PBXShellScriptBuildPhase;").count() == 3
            && pbx.matches(EDGE).count() == 1
            && pbx.matches(COPY).count() == 1
            && pbx.matches(START).count() == 1
            && pbx.matches(SETTING).count() == 2
            && !pbx.contains("64B1F0859919B5DCFB424351")
            && pbx.contains("BradOSWidget.appex in Embed Foundation Extensions")
            && pbx.contains("BradOSWatch.app in Embed Watch Content")
            && pbx.contains("target = 67BC99C8C48B6DC4F03F699D /* BradOSWatch */;"),
        "expected original 13 object project with both embeds",
    )?;
    let app = pbx
        .split_once("2AA2633E5BF785D602CA3892 /* BradOS */ = {")
        .and_then(|(_, tail)| tail.split_once("\n\t\t};"))
        .ok_or(Error::other("missing BradOS target"))?
        .0;
    require(
        app.contains(EDGE)
            && app.contains(COPY)
            && app.contains("/* Frameworks */,\n\t\t\t\t383E944A18A5B17710BBFB5F"),
        "missing late embed anchor",
    )?;
    let mut text = pbx
        .replace(EDGE, "")
        .replace(COPY, &format!("{BEFORE}{COPY}"))
        .replace(START, &format!("{START}{PHASE}"))
        .replace(SETTING, &format!("{SANDBOX}{SETTING}"));
    remove_block(
        &mut text,
        "\t\t81FDB819AD4B8B0A82D92F45 /* PBXTargetDependency */ = {",
        "target = 8A7135F3BB1083CFAEC8256F /* BradOSWidget */;",
    )?;
    remove_block(
        &mut text,
        "\t\tA90A4D9D76289FC42CABD7BE /* PBXContainerItemProxy */ = {",
        "remoteGlobalIDString = 8A7135F3BB1083CFAEC8256F;",
    )?;
    require(
        !text.contains("81FDB819AD4B8B0A82D92F45") && !text.contains("A90A4D9D76289FC42CABD7BE"),
        "unexpected widget dependency reference",
    )?;
    require(
        scheme
            .matches("buildImplicitDependencies = \"YES\"")
            .count()
            == 1
            && scheme.contains("parallelizeBuildables = \"YES\""),
        "unexpected scheme",
    )?;
    for name in ["BradOS", "BradOSWidget", "BradOSWatch", "FactorySwiftLint"] {
        require(
            scheme
                .split("<BuildActionEntry")
                .skip(1)
                .filter_map(|s| s.split_once("</BuildActionEntry>"))
                .filter(|(e, _)| {
                    e.contains(&format!("BlueprintName = \"{name}\""))
                        && e.contains("buildForRunning = \"YES\"")
                })
                .count()
                == 1,
            "missing explicit runnable scheme entry",
        )?;
    }
    Ok((
        text,
        scheme.replace(
            "buildImplicitDependencies = \"YES\"",
            "buildImplicitDependencies = \"NO\"",
        ),
    ))
}

pub(super) fn install(graph: &graph::Graph) -> io::Result<()> {
    let native = graph.objects(&fs::read_to_string(PBX)?)?;
    let (pbx, scheme) = rewrite(&native, &fs::read_to_string(SCHEME)?)?;
    fs::write(PBX, pbx)?;
    fs::write(SCHEME, scheme)?;
    Ok(())
}

pub(super) fn verify() -> io::Result<()> {
    let products = Path::new("dd/Build/Products/Debug-iphonesimulator");
    let widget = products.join("BradOSWidget.appex");
    let embedded = products.join("Brad OS.app/PlugIns/BradOSWidget.appex");
    for path in ["BradOSWidget", "Info.plist", "_CodeSignature/CodeResources"] {
        let actual = fs::read(embedded.join(path))?;
        require(
            !actual.is_empty() && actual == fs::read(widget.join(path))?,
            "embedded widget differs from signed source",
        )?;
    }
    for target in [&widget, &embedded] {
        output(cmd("/usr/bin/codesign", &["--verify", "--strict"]).arg(target))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_widget_edge_moves_and_all_targets_must_still_build() {
        let pbx = format!(
            "{objects}{scripts}{START}{SETTING}{SETTING}\
            BradOSWidget.appex in Embed Foundation Extensions\n\
            BradOSWatch.app in Embed Watch Content\n\
            target = 67BC99C8C48B6DC4F03F699D /* BradOSWatch */;\n\
            2AA2633E5BF785D602CA3892 /* BradOS */ = {{\n\
            /* Frameworks */,\n{COPY}\t\t\t);\n\t\t\tdependencies = (\n{EDGE}\t\t\t);\n\t\t}};\n\
            \t\t81FDB819AD4B8B0A82D92F45 /* PBXTargetDependency */ = {{\n\
            target = 8A7135F3BB1083CFAEC8256F /* BradOSWidget */;\n\t\t}};\n\
            \t\tA90A4D9D76289FC42CABD7BE /* PBXContainerItemProxy */ = {{\n\
            remoteGlobalIDString = 8A7135F3BB1083CFAEC8256F;\n\t\t}};\n",
            objects = "com.apple.product-type.objfile\n".repeat(13),
            scripts = "isa = PBXShellScriptBuildPhase;\n".repeat(3)
        );
        let mut scheme =
            String::from("buildImplicitDependencies = \"YES\" parallelizeBuildables = \"YES\"");
        for name in ["BradOS", "BradOSWidget", "BradOSWatch", "FactorySwiftLint"] {
            scheme.push_str(&format!(
                "<BuildActionEntry buildForRunning = \"YES\">BlueprintName = \"{name}\"</BuildActionEntry>"
            ));
        }
        let (out, build) = rewrite(&pbx, &scheme).unwrap();
        assert!(out.contains(&format!("{BEFORE}{COPY}")));
        assert!(out.contains(PHASE));
        assert!(out.contains("/* BradOSWatch */;"));
        assert!(!out.contains(EDGE));
        assert_eq!(out.matches(SANDBOX).count(), 2);
        assert!(build.contains("buildImplicitDependencies = \"NO\""));
        assert!(rewrite(&out, &build).is_err());
        for bad in [
            pbx.replace(EDGE, ""),
            pbx.replace("/* BradOSWidget */;", "/* BradOSWatch */;"),
            pbx.replace("/* Frameworks */", "/* Resources */"),
            pbx.replace(COPY, &COPY.repeat(2)),
            pbx.replace("remoteGlobalIDString", "wrong"),
        ] {
            assert!(rewrite(&bad, &scheme).is_err());
        }
        for missing in [
            "BradOSWidget",
            "BradOSWatch",
            "FactorySwiftLint",
            "parallelizeBuildables",
        ] {
            assert!(rewrite(&pbx, &scheme.replace(missing, "other")).is_err());
        }
    }
}
