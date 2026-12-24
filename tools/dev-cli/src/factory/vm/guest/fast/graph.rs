//! The Darwin source closure of BradOSCore and the pinned FirebaseAppCheck
//! product. Only these dependency targets come from the template. The actual
//! app, its settings, entitlements, embedded targets and schemes come from the
//! staged project. No compiled package or generated accessor is imported.
use super::*;
use serde_json::{json, Value};
use std::collections::BTreeMap;

#[derive(Deserialize)]
struct Target {
    source: String,
    #[serde(default)]
    swift: bool,
    #[serde(default)]
    depends: Vec<String>,
    settings: BTreeMap<String, Value>,
}

#[derive(Deserialize)]
struct Products {
    defaults: BTreeMap<String, Value>,
    targets: BTreeMap<String, Target>,
}

#[derive(Deserialize)]
pub(super) struct Graph {
    objects: Products,
    bundles: Products,
    app: BTreeMap<String, Value>,
}

fn link(name: &str) -> Value {
    json!({"target":name,"link":true,"embed":false})
}

impl Products {
    fn add(&self, project: &mut Value, bundle: bool) -> io::Result<()> {
        for (name, input) in &self.targets {
            let mut settings = self.defaults.clone();
            settings.extend(input.settings.clone());
            settings.insert("PRODUCT_MODULE_NAME".into(), json!(name.replace('-', "_")));
            let mut target = json!({"platform":"iOS","deploymentTarget":if name=="BradOSCore" {"17.0"} else {"12.0"}});
            if bundle {
                target["type"] = json!("bundle");
                target["sources"] = json!([{"path":input.source,"buildPhase":"resources"}]);
            } else {
                // XcodeGen 2.44 cannot emit objfile. Use an unembedded
                // intermediate type until the final PBX transformation.
                target["type"] = json!("library.dynamic");
                settings.insert("EXECUTABLE_NAME".into(), json!(format!("{name}.o")));
                let pattern = if input.swift { "**/*.swift" } else { "**/*.m" };
                target["sources"] = json!([{"path":input.source,"includes":[pattern]}]);
                target["dependencies"] = Value::Array(
                    input
                        .depends
                        .iter()
                        .map(|dep| json!({"target":dep,"link":false,"embed":false}))
                        .collect(),
                );
            }
            target["settings"] = json!({"base":settings});
            require(
                project["targets"][name].is_null(),
                "app already declares a dependency target",
            )?;
            project["targets"][name] = target;
        }
        Ok(())
    }
}

impl Graph {
    pub(super) fn pinned() -> io::Result<Self> {
        Ok(serde_json::from_str(include_str!("dependencies.json"))?)
    }

    pub(super) fn apply(&self, project: &mut Value, symbols: bool) -> io::Result<()> {
        let packages = project
            .as_object_mut()
            .and_then(|map| map.remove("packages"))
            .ok_or(Error::other("missing packages"))?;
        require(
            packages.as_object().is_some_and(|m| m.len() == 4)
                && packages["SwiftLintPlugins"]["revision"] == SWIFTLINT_REVISION,
            "unexpected package declarations",
        )?;
        self.objects.add(project, false)?;
        self.bundles.add(project, true)?;
        let app = &mut project["targets"]["BradOS"];
        let mut links: Vec<_> = self.objects.targets.keys().map(|name| link(name)).collect();
        for framework in ["DeviceCheck.framework", "UIKit.framework", "libz.tbd"] {
            links.push(json!({"sdk":framework}));
        }
        for name in self.bundles.targets.keys() {
            links.push(json!({"target":name,"embed":true,"link":false}));
        }
        let old = app["dependencies"]
            .as_array()
            .ok_or(Error::other("missing app dependencies"))?;
        links.extend(
            old.iter()
                .filter(|dep| dep.get("target").is_some())
                .cloned(),
        );
        app["dependencies"] = Value::Array(links);
        let base = &mut app["settings"]["base"];
        for (key, value) in &self.app {
            base[key] = value.clone();
        }
        base["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] = json!("$(inherited) BRAD_OS_FACTORY_OTLP");
        if !symbols {
            base["ASSETCATALOG_COMPILER_GENERATE_ASSET_SYMBOLS"] = json!("NO");
        }
        for name in ["BradOSTests", "BradOSWidget"] {
            let deps = project["targets"][name]["dependencies"]
                .as_array_mut()
                .ok_or(Error::other("missing Core link"))?;
            let item = deps
                .iter_mut()
                .find(|v| v["package"] == "BradOSCore")
                .ok_or(Error::other("missing Core package"))?;
            *item = link("BradOSCore");
        }
        Ok(())
    }

    pub(super) fn objects(&self, text: &str) -> io::Result<String> {
        let mut result = text.to_string();
        for (key, replacement) in [
            (
                "com.apple.product-type.library.dynamic",
                "com.apple.product-type.objfile",
            ),
            ("compiled.mach-o.dylib", "compiled.mach-o.objfile"),
        ] {
            require(
                result.matches(key).count() == self.objects.targets.len(),
                "unexpected object target count",
            )?;
            result = result.replace(key, replacement);
        }
        for name in self.objects.targets.keys() {
            let product = format!("{name}.dylib");
            require(
                result.contains(&format!("path = {product};"))
                    || result.contains(&format!("path = \"{product}\";")),
                "missing object product",
            )?;
            result = result.replace(&product, &format!("{name}.o"));
        }
        require(
            ![
                ".dylib",
                "XCRemoteSwiftPackageReference",
                "XCLocalSwiftPackageReference",
                "XCSwiftPackageProductDependency",
            ]
            .iter()
            .any(|s| result.contains(s))
                && result.matches("com.apple.product-type.bundle\"").count() == 7,
            "incomplete factory project",
        )?;
        Ok(result)
    }

    pub(super) fn privacy(&self, phone: &Path) -> io::Result<()> {
        let plist = |path: &Path| -> io::Result<Value> {
            let data = output(cmd("/usr/bin/plutil", &["-convert", "json", "-o", "-"]).arg(path))?;
            Ok(serde_json::from_slice(&data)?)
        };
        for (bundle, input) in &self.bundles.targets {
            let original = Path::new("ios/BradOS").join(&input.source);
            let packaged = phone.join(format!("{bundle}.bundle/PrivacyInfo.xcprivacy"));
            require(
                plist(&original)? == plist(&packaged)?,
                "dependency privacy manifest mismatch",
            )?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pinned_graph_preserves_package_settings_and_resources() {
        let graph = Graph::pinned().unwrap();
        assert_eq!(graph.objects.targets.len(), 13);
        assert_eq!(graph.bundles.targets.len(), 7);
        for m in graph.objects.targets.values() {
            for d in &m.depends {
                assert!(
                    graph.objects.targets.contains_key(d) || graph.bundles.targets.contains_key(d)
                );
            }
            assert_eq!(
                m.settings["GCC_PREPROCESSOR_DEFINITIONS"] == "$(inherited)",
                m.swift
            );
            assert!(m.settings["SWIFT_ACTIVE_COMPILATION_CONDITIONS"]
                .as_str()
                .unwrap()
                .contains("SWIFT_PACKAGE"));
        }
        for (name, t) in &graph.bundles.targets {
            assert!(t.source.ends_with("/Resources/PrivacyInfo.xcprivacy"));
            assert!(graph
                .objects
                .targets
                .values()
                .any(|m| m.depends.contains(name)));
        }
        assert!(graph.objects("broken project").is_err());
    }

    #[test]
    fn object_conversion_requires_every_expected_product_and_no_package_references() {
        let graph = Graph::pinned().unwrap();
        let mut pbx = "com.apple.product-type.bundle\"\n".repeat(7);
        for name in graph.objects.targets.keys() {
            pbx.push_str(&format!(
                "com.apple.product-type.library.dynamic compiled.mach-o.dylib path = {name}.dylib;\n"
            ));
        }
        let converted = graph.objects(&pbx).unwrap();
        assert_eq!(converted.matches("compiled.mach-o.objfile").count(), 13);
        assert!(converted.contains("path = BradOSCore.o;"));
        for change in [
            pbx.replace("BradOSCore.dylib", "substitute.dylib"),
            pbx.replace("type.bundle", "type.framework"),
            format!("{pbx}XCLocalSwiftPackageReference"),
            format!("{pbx}unexpected.dylib"),
        ] {
            assert!(graph.objects(&change).is_err());
        }
    }

    #[test]
    fn changes_dependencies_without_replacing_the_app() {
        let graph = Graph::pinned().unwrap();
        let mut app = json!({
        "packages":{"SwiftLintPlugins":{"revision":SWIFTLINT_REVISION},"BradOSCore":{},"Firebase":{},"OpenTelemetry":{}},
        "targets":{
          "BradOS":{"dependencies":[{"target":"BradOSWidget"},{"target":"BradOSWatch"}],
              "settings":{"base":{"INFOPLIST_FILE":"mine.plist"}}},
          "BradOSWidget":{"dependencies":[{"package":"BradOSCore"}]},
          "BradOSTests":{"dependencies":[{"target":"BradOS"},{"package":"BradOSCore"}]}
        }});
        graph.apply(&mut app, false).unwrap();
        assert_eq!(
            app["targets"]["BradOS"]["settings"]["base"]["INFOPLIST_FILE"],
            "mine.plist"
        );
        assert_eq!(
            app["targets"]["BradOS"]["settings"]["base"]
                ["ASSETCATALOG_COMPILER_GENERATE_ASSET_SYMBOLS"],
            "NO"
        );
        assert_eq!(
            app["targets"]["BradOS"]["dependencies"]
                .as_array()
                .unwrap()
                .len(),
            25
        );
        assert_eq!(
            app["targets"]["BradOSWidget"]["dependencies"][0],
            link("BradOSCore")
        );
        assert!(graph.apply(&mut app, true).is_err());
    }
}
