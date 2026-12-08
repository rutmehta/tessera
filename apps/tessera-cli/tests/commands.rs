use assert_cmd::Command;
use serde_json::Value;

#[test]
fn command_discovery_uses_the_headless_mcp_registry() {
    let output = Command::new(assert_cmd::cargo::cargo_bin!("tessera"))
        .args(["commands", "--json"])
        .assert()
        .success()
        .get_output()
        .stdout
        .clone();
    assert_eq!(
        serde_json::from_slice::<Value>(&output).unwrap(),
        tessera_mcp::schema::commands()
    );
}

#[test]
fn command_dispatch_rejects_invalid_parameters() {
    let dir = tempfile::tempdir().unwrap();
    for (params, valid) in [("{}", true), (r#"{"query":42}"#, false), ("[]", false)] {
        let mut cli = Command::new(assert_cmd::cargo::cargo_bin!("tessera"));
        let call = cli
            .args(["command", "list_images", "--params", params, "--app-dir"])
            .arg(dir.path())
            .assert();
        if valid {
            call.success();
        } else {
            call.failure();
        }
    }
}
