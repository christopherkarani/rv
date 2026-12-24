//! Times `rv hook claude` from process start to process end.
//!
//! `cargo run --release -p rv-cli --example cold_start -- target/release/rv`
//!
//! Prints milliseconds. An agent waits this long on every command, so a lane
//! that makes it slower says so (LANES.md).

#![allow(clippy::unwrap_used, clippy::expect_used, clippy::indexing_slicing)]

use std::fs::File;
use std::process::{Command, Stdio};
use std::time::Instant;

const RUNS: usize = 1_000;

fn main() {
    let rv = std::env::args().nth(1).expect("the path of a release build of rv");
    let home = std::env::temp_dir().join(format!("rv-cold-start-{}", std::process::id()));
    let installed = home.join(".rv2/bin/rv");
    std::fs::create_dir_all(installed.parent().unwrap()).unwrap();
    std::fs::copy(rv, &installed).unwrap();

    let script: String = (0..120)
        .map(|n| format!("echo step {n} && grep -rn 'TODO {n}' src | head -5 > out-{n}.txt\n"))
        .collect();
    let commands = [
        ("short, runs", "ls -la src".to_owned()),
        ("short, stops", "git reset --hard".to_owned()),
        ("120 lines, runs", script.clone()),
        ("120 lines, stops", format!("{script}git reset --hard\n")),
    ];
    println!("{:<18} {:>7} {:>7} {:>7}", "", "p50", "p95", "p99");
    for (name, command) in commands {
        let request = serde_json::json!({
            "hook_event_name": "PreToolUse", "session_id": "s", "cwd": home,
            "tool_name": "Bash", "tool_input": { "command": command },
        });
        let file = home.join("request.json");
        std::fs::write(&file, request.to_string()).unwrap();
        let mut times: Vec<f64> = (0..RUNS)
            .map(|_| {
                let input = File::open(&file).unwrap();
                let start = Instant::now();
                let status = Command::new(&installed)
                    .args(["hook", "claude"])
                    .stdin(input)
                    .stdout(Stdio::null())
                    .status()
                    .unwrap();
                assert!(status.success());
                start.elapsed().as_secs_f64() * 1_000.0
            })
            .collect();
        times.sort_by(f64::total_cmp);
        let at = |percent: usize| times[RUNS * percent / 100];
        println!("{name:<18} {:>7.2} {:>7.2} {:>7.2}", at(50), at(95), at(99));
    }
    std::fs::remove_dir_all(home).unwrap();
}
