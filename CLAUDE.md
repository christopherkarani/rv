# rv: notes for agents

[ARCHITECTURE.md](ARCHITECTURE.md) says how rv is built and why. Only what the
compiler and the tests cannot catch is here.

## Judgment

- Errors, timeouts and panics in the guard end in a stop. Text that rv cannot
  read runs and is logged. Hook code switches on the verdict; it never takes a
  missing word for a yes.
- Fix the reader or the rule, never the expectation: do not edit or delete a row
  in `crates/rv-testkit/fixtures` or `crates/rv-guard/tests` to turn a test green.
  A row whose answer is worse than rv's goes into `settled.json` with its reason.
- A fix for a false stop must not let the harmful neighbour run. Each rule has
  commands it must stop and look-alikes that must run; add both.
- No modes, no questions, no codes. What rv stops, a person runs by hand.
- Rules are written from the tools' own manuals. Do not copy them from another
  guard's rule list.
- rv never calls the part of Kingfisher that asks a service whether a key works.
  That would send the key away.
- rv never reads an agent's login.
- rv lives in `~/.rv` and as `~/.local/bin/rv`. It never reads or writes
  `~/.config/rv` or `~/.local/state/rv`: they were the Swift rv's.

## Code

- `unsafe` is forbidden, warnings are errors, and the hook has no `unwrap`.
- One place for how rv looks: `crates/rv-cli/src/look`. Screens print nothing by
  themselves.
- Words a person reads are short, whole sentences.
- `cargo test` must keep `SIGHUP`: two tests need it, so do not start it under
  `nohup`.
- Tests touch no home folder but their own, and need no network.
- Made-up keys in tests are put together from parts, so that nobody's scanner
  takes them for real ones.
- This repository is public: no recorded commands, names, paths or keys of
  anybody.
