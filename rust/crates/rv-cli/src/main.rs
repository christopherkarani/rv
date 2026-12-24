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

fn main() -> ExitCode {
    let mut arguments = std::env::args_os().skip(1);
    if arguments.next().is_some_and(|first| first == "hook") {
        return hook::answer(arguments.next().as_deref());
    }
    match screens::show(args::Rv::parse().command) {
        Ok(code) => code,
        Err(error) => {
            look::error(&error);
            ExitCode::from(error.exit_code())
        }
    }
}
