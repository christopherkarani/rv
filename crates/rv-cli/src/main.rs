//! The `rv` command.
//!
//! `rv hook <agent>` is answered before anything else is set up: it is what
//! an agent waits for on every command.

mod analytics;
mod args;
mod hear;
mod help;
mod hook;
mod look;
mod person;
mod release;
mod screens;
mod typo;

use std::ffi::OsString;
use std::process::ExitCode;

use rv_box::ports;
use rv_core::Paths;
use screens::boxed;

fn main() -> ExitCode {
    let mut arguments = std::env::args_os().skip(1);
    match arguments.next() {
        Some(first) if first == "hook" => return hook::answer(arguments.next().as_deref()),
        Some(first) if first == "hear" => return hear::listen(arguments.next().as_deref()),
        Some(first) if first == boxed::INSIDE => return boxed::start_inside(arguments),
        Some(first) if first == ports::WORD => {
            ports::inside();
            return ExitCode::SUCCESS;
        }
        Some(first) if first == boxed::WATCH => return boxed::watch(arguments.next().as_deref()),
        _ => {}
    }
    let words: Vec<OsString> = std::env::args_os().skip(1).collect();
    let (name, code) = match typo::read(&words) {
        Ok(command) => {
            let name = analytics::name(command.as_ref());
            let code = screens::show(command).unwrap_or_else(|error| {
                look::error(&error);
                ExitCode::from(error.exit_code())
            });
            (name, code)
        }
        Err(code) => (Some(if code == ExitCode::SUCCESS { "help" } else { "unknown" }), code),
    };
    if let Ok(paths) = Paths::installed() {
        analytics::count(name, code, &paths);
    }
    code
}
