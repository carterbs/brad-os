use std::process::Command;
#[test]
fn tag_service_accepts_no_legacy_promotion_commands_or_config_override() {
    let run = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_factory-release"))
            .args(args)
            .output()
            .unwrap()
    };
    let help = run(&["--help"]);
    assert!(help.status.success());
    assert!(String::from_utf8(help.stdout).unwrap().contains("--auto"));
    for command in [
        &["cycle", "--config", "other"][..],
        &["--auto", "tag"],
        &["--auto", "--config", "other"],
        &["--approve"],
        &["--auto"],
    ] {
        assert!(!run(command).status.success());
    }
}
