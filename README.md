# rv

Your agent gets its own computer. You keep yours.

rv stands between a coding agent and the things it could break. It is one
program without a daemon, for Macs with Apple Silicon and for Linux.

- **Guard.** Before an agent runs a command or touches a file, rv looks at it.
  What would do harm stops, with the reason and a safer way. Everything else runs.
- **Undo.** Before something is deleted or written over, rv keeps a copy.
  `rv undo` puts it back.
- **Keys.** An agent works with a stand-in. rv puts the real key in on its way to
  the one service it belongs to, and takes it out of the answer.
- **Box.** `rv claude` runs the agent in a small machine of its own, on a copy of
  the project. The work comes home when the agent ends.
- **Log.** `rv log` and `rv why` show what was decided, on this computer alone.

It guards Claude Code, Codex, Cursor, OpenCode, Pi, Antigravity, Grok, Hermes,
OpenClaw and Muse. The first two, OpenCode, Pi and Antigravity can run in a box.

**This is a version to try, not a release.** [ARCHITECTURE.md](ARCHITECTURE.md)
says how it is built, what it does not protect against
([section 12](ARCHITECTURE.md#12-what-it-protects-against-honestly)) and what is
[not proven yet](ARCHITECTURE.md#what-is-not-proven-yet).

The rv to install today is 0.3.3, which is written in Swift:
`curl -fsSL https://rykanv.com/install | sh`. Its code is at
[christopherkarani/rykanv](https://github.com/christopherkarani/rykanv). Both are
called `rv`, so take that one off before you try this one.

## Build it

It takes a C compiler, Python 3 and [rustup](https://rustup.rs), which gets the
right Rust by itself.

```sh
release/build.sh                              # into release/out/<this computer>
sh release/put-in.sh release/out/macos-arm64  # into ~/.rv, then its setup
rv uninstall                                  # and off again
```

A build made this way sends nothing to anyone. One with a PostHog key in it sends
anonymous counts, after `rv setup` said so
([section 20](ARCHITECTURE.md#20-what-rv-sends-to-its-makers)).

## Work on it

```sh
cargo test --workspace
cargo clippy --workspace --all-targets -- -D warnings
cargo fmt --all --check
bash release/test.sh
python3 release/mac-check/check.py            # real boxes, on a Mac
```

What must stop and what must run is written in `crates/rv-guard/tests` and
`crates/rv-testkit/fixtures`. How to add a rule stands at the top of
`crates/rv-packs/src/lib.rs`.

rv is under the [Apache License 2.0](LICENSE). [NOTICE](NOTICE) names the work of
others in this repository.
