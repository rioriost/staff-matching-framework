use std::{
    net::TcpListener,
    process::{Command, Output, Stdio},
    thread,
    time::{Duration, Instant},
};

fn run_startup(mode: &str, port: u32) -> Output {
    let mut child = Command::new(env!("CARGO_BIN_EXE_staff-matching-api-bff"))
        .env("STAFFMATCH_EXECUTION_MODE", mode)
        .env("RUST_LOG", "info")
        .env("PORT", port.to_string())
        .env_remove("BFF_AUTH_SECRET")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("run the BFF binary");
    let deadline = Instant::now() + Duration::from_secs(10);
    while child.try_wait().unwrap().is_none() {
        if Instant::now() >= deadline {
            child.kill().unwrap();
            let output = child.wait_with_output().unwrap();
            panic!("BFF startup did not exit: {output:?}");
        }
        thread::sleep(Duration::from_millis(10));
    }
    child.wait_with_output().unwrap()
}

#[test]
fn invalid_port_is_reported_before_server_startup() {
    let output = run_startup("production", 65_536);
    assert!(!output.status.success());
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("PORT must be a valid TCP port"),
        "{output:?}"
    );
    assert!(!String::from_utf8_lossy(&output.stdout).contains("listening on"));
}

#[test]
fn failed_bind_does_not_report_a_listening_service() {
    let occupied = TcpListener::bind(("0.0.0.0", 0)).unwrap();
    let output = run_startup("demo", u32::from(occupied.local_addr().unwrap().port()));

    assert!(!output.status.success());
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("AddrInUse"),
        "{output:?}"
    );
    assert!(!String::from_utf8_lossy(&output.stdout).contains("listening on"));
}
