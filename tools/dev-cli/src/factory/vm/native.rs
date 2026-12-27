//! Fixed development checks over the existing worker lease. Only journeys
//! can produce UI evidence or reusable Core test receipts.
use super::*;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Mode {
    BuildForTesting,
    BradOSTests,
}

impl Mode {
    pub(super) fn flag(arg: &str) -> Option<Self> {
        match arg {
            "--build-for-testing" => Some(Self::BuildForTesting),
            "--brados-tests" => Some(Self::BradOSTests),
            _ => None,
        }
    }

    pub(super) fn payload(self) -> &'static [u8] {
        match self {
            Self::BuildForTesting => b"factory-vm/v1 build-for-testing",
            Self::BradOSTests => b"factory-vm/v1 BradOSTests",
        }
    }

    pub(super) fn requested(data: &[u8]) -> Option<Self> {
        [Self::BuildForTesting, Self::BradOSTests]
            .into_iter()
            .find(|mode| data == mode.payload())
    }

    pub(super) fn matches(self, evidence: &Evidence) -> bool {
        evidence.native == Some(self)
            && evidence.images.is_empty()
            && evidence.captures == [0, 0]
            && evidence.bundles.is_empty()
            && evidence.core.is_none()
    }
}

pub(super) fn save(
    dest: &Path,
    reply: &[u8],
    source: &str,
    mode: Mode,
    tree: &str,
    checked_tree: io::Result<Vec<u8>>,
) -> io::Result<()> {
    let evidence: Evidence = serde_json::from_slice(reply)?;
    fs::create_dir(dest)?;
    fs::write(dest.join("native.log"), &evidence.log)?;
    fs::write(dest.join("requested-source.txt"), source)?;
    require(
        checked_tree.is_ok_and(|actual| actual == format!("{tree}\n").as_bytes()),
        "staged tree changed or could not be verified; native.log is diagnostic only",
    )?;
    require(
        mode.matches(&evidence),
        "native check needs a matching qualified guest; see native.log",
    )?;
    require(
        evidence.passed,
        "offline native check failed; see native.log",
    )?;
    fs::rename(
        dest.join("requested-source.txt"),
        dest.join("native-source.txt"),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exact_native_modes_do_not_masquerade_as_journeys() {
        for (flag, mode) in [
            ("--build-for-testing", Mode::BuildForTesting),
            ("--brados-tests", Mode::BradOSTests),
        ] {
            assert_eq!(Mode::flag(flag), Some(mode));
            assert_eq!(Mode::requested(mode.payload()), Some(mode));
            assert!(Mode::requested(&[mode.payload(), b"\n"].concat()).is_none());
        }
        assert_eq!(Mode::flag("Journey.swift"), None);
    }

    #[test]
    fn only_a_matching_pass_on_the_staged_tree_writes_a_native_receipt() {
        let work = tempfile::tempdir().unwrap();
        let cases = [
            ("pass", Some(Mode::BradOSTests), true, "tree\n", vec![]),
            ("failure", Some(Mode::BradOSTests), false, "tree\n", vec![]),
            ("moved", Some(Mode::BradOSTests), true, "other\n", vec![]),
            ("old", None, true, "tree\n", vec![]),
            (
                "build-only",
                Some(Mode::BuildForTesting),
                true,
                "tree\n",
                vec![],
            ),
            (
                "ui",
                Some(Mode::BradOSTests),
                true,
                "tree\n",
                vec!["iVBORw0KGgo="],
            ),
        ];
        for (label, mode, passed, readback, images) in cases {
            let dest = work.path().join(label);
            let reply = serde_json::to_vec(&serde_json::json!({
                "passed": passed, "log": label, "images": images, "native": mode,
            }))
            .unwrap();
            let exact_pass = label == "pass";
            assert_eq!(
                save(
                    &dest,
                    &reply,
                    "tree\nmode\narchive\n",
                    Mode::BradOSTests,
                    "tree",
                    Ok(readback.as_bytes().to_vec())
                )
                .is_ok(),
                exact_pass
            );
            assert_eq!(fs::read_to_string(dest.join("native.log")).unwrap(), label);
            assert_eq!(dest.join("native-source.txt").exists(), exact_pass);
            assert_eq!(dest.join("requested-source.txt").exists(), !exact_pass);
            assert!(!dest.join("source.txt").exists());
            assert!(!dest.join("core.receipt").exists());
        }
    }
}
