//! The `rv` command.
//!
//! `rv hook <agent>` is answered before anything else is set up: it is what
//! an agent waits for on every command.

mod args;
mod hook;
mod look;
mod person;
mod screens;

use std::process::ExitCode;

use clap::Parser as _;
use screens::boxed;

fn main() -> ExitCode {
    let mut arguments = std::env::args_os().skip(1);
    match arguments.next() {
        Some(first) if first == "hook" => return hook::answer(arguments.next().as_deref()),
        Some(first) if first == boxed::INSIDE => return boxed::start_inside(arguments),
        Some(first) if first == boxed::WATCH => return boxed::watch(arguments.next().as_deref()),
        _ => {}
    }
    match screens::show(args::Rv::parse().command) {
        Ok(code) => code,
        Err(error) => {
            look::error(&error);
            ExitCode::from(error.exit_code())
        }
    }
}
