# How rv's CLI looks and talks

One look for every screen rv prints, for people and agents. Chris approved
it on 20 Dec 2026 ("rv CLI one look", the bolder version:
https://claude.ai/artifact/9zwY2rxuBE8bHV8sEWvrbG). The page is the source of
truth; this file is the rules it boils down to. Sections marked **checked**
are counted by `Scripts/agent-rules.py` (`cli-style`) and only go down
(`Scripts/agent-rules/cli-style.baseline`); a failure links back here.

The API lives in `Sources/RVTheme`: `Ink` (colours, marks, lines),
`InkBold.swift` (title, pill, bar, spark, meter, change, link), `Screen`
(a screen as data) and `TerminalPowers`. Motion lives in
`Sources/RVCLI/Ink` (`InkSteps`, `InkPicker`).

## The shape of a screen

```
◆ rv why   STOPPED                               claude · 4m ago     header
                                                                     gap
  ▌ git push --force origin main                                     card (the one thing that matters)
  ▌ Rewrites main on the remote.
                                                                     gap
  Rule      Git · force push to a shared branch                      rows
  Safer     git push --force-with-lease
                                                                     gap
> The whole run: rv term 42                                          next step (one, last)
```

- **Header.** Every screen a person reads opens with `Ink.header` (or
  `Screen.Block.header`): `◆ rv` and the command's word in bold
  (Chris, 21 Dec 2026, in place of the white badge), lowercase, the ◆ red
  with `STOPPED`, green when on, amber while watching or observing. At most one verdict pill
  (`STOPPED`, `ON`, `WATCHING`, `OFF`), then grey context. In a pipe it
  reads `◆ rv why · stopped · claude`.
- **Results** lead with a mark: `✓` done, `✕` stopped or failed, `◐`
  needs a look or watching, `○` off or not set up, `●` on and live,
  `↶` kept so it can come back. `◆` is rv's own mark and only ever sits before `rv`
  or a line rv speaks. A solid block is always a verdict.
- **Rows**: two-space indent, a Title-case label column, details grey,
  numbers with thousands separators.
- **A card** (`Ink.bar`, `▌`) holds the one thing that matters: the command
  rv stopped, the file that failed. Never decoration.
- **The next step** is one line, last: grey `>`, plain words, a colon, the
  command in blue. When only the owner can type it, end with
  `· you, with Touch ID` (`Screen.ownerTail`).
- **Empty** is a `>` line that says nothing is there and the one command
  that fills it. Nothing to do exits 0.

## errors

**Checked** (`rv:`, `rv \(command):` and `rv … failed:` prefixes in text
a person reads).

An error is `✕ What happened.` in bold, a blank line, a grey label, then
each way out indented four, in blue (`Ink.error`, `CLIUsageError`,
`Screen.Block.error`, `CommandContext.failError`). Why it happened and
what was left alone go grey between the two (`failError(_:detail:)`).
Never `rv:`, `rv connect:`, `rv setup failed:`, `Error:`. Throw and let
`CLIErrorRender` print it; under an agent's markers with stderr off a
terminal, the error is one JSON line instead (approved 11 Dec 2026).

```swift
// Before
writeStderr("rv keys: no key called \(name)\n")
throw ExitCode(1)

// After
throw CLIUsageError("No key called \(name).", examples: ["rv keys"])
```

## next-mark

**Checked** (`→` in text a person reads).

The next step leads with a grey `>`; `→` is gone from CLI text. Use
`Ink.hint` / `Screen.Block.next`. rv for Mac draws its own arrow.

## escapes

**Checked** (raw `\u{1B}[` outside `Sources/RVTheme` and `Sources/RVCLI/Ink`).

Colours come from `Ink`, never from an escape typed in a command. Motion
escapes (cursor moves, clears) live in `Sources/RVCLI/Ink`.

## palette

**Checked** (direct `palette.<slot>` use outside RVTheme and the writers).

Paint with `Ink` (`detail`, `command`, `name`, `good`, `warn`, `bad`,
`mark`, `paint(_:_:)`), not palette slots. `heading` and `trace` are
retired: they paint bold and command blue.

## Colour

Six inks: plain text, grey details, blue commands, bold names, green good,
amber needs-a-look, red stopped. Truecolor terminals get the exact Vercel
hues (`Palette.Hues`); 256 colours and 16 colours get the nearest set; a
light terminal gets its own darker set; `NO_COLOR`, a pipe and CI get none.
Meaning never depends on colour alone: every coloured thing also has a mark
or a word.

## Charts

`Ink.spark` (a week: `▁▂▁▃▅▂▇`), `Ink.meter` (`▇▇▇▇░░░░`), `Ink.change`
(`+12 −8`). Each sits beside its number; colour off they print nothing, so
a pipe loses no meaning.

## Motion

Only for a person at a terminal (`InkMotion.allowed`): never in a pipe,
under an agent, in CI, or with `RV_NO_MOTION=1`.

- A spinner only for a wait of 300 ms or more; every step on screen at
  least 0.45 s; the ✓ pops; one shimmer on the last success line.
- A group of steps folds into one line when they all pass
  (`InkSteps.beginGroup` / `foldGroup`): `✓ Terraform is protected  3 steps [0.9s]`.
  Without motion the steps stay and the summary follows.
- Times show only for work of 100 ms or more (`Ink.timingIfWorthIt`).

## Pickers

`InkPicker` for choosing among things (rv undo, protect, keys remove, box
list): arrow keys, type to filter, a preview, Enter picks, Esc leaves. Only
when `InkPicker.available` is true; otherwise print the list and the exact
command to type, and never wait for input.

`InkBoard` for a list that stays open to act on (box list): ↑↓ move, Enter
opens a row, Space ticks, one letter per action (`x` closes), Esc leaves the
list on screen. It asks in the same place before anything an agent or a file
would lose. Same condition as `InkPicker`.

## Terminal powers

`TerminalPowers` (from `ThemeProbe.powers`): OSC 8 links (`Ink.link`), tab
and Dock progress and a tab title (`InkSteps` groups do this), and one
notification when a group that took 15 s or more ends. Detected from
`TERM_PROGRAM` only; off in tmux, pipes, CI, under agents, and with
`RV_TERMINAL_POWERS=0`.

## Agents and pipes

- A pipe gets the same words a person sees: no colour, bars, charts
  or motion. Nothing switches to JSON because stdout is a pipe.
- `--json` gives JSON on every read command. JSON uses the screen's plain
  words (harm, undo), never a pack file's raw text, and a `next` object
  (`say`, `command`, `needs_you`) when there is a next step.
- Exit codes come only from `ExitStatus`: 0 done or nothing to do, 1
  stopped or failed, 2 what you named is not there, 64 usage, 77 needs you
  (Touch ID, password, your own terminal); kept codes as listed there.

## Adding a command screen

1. Build its `Screen` (or its lines through `Ink`) from plain data, with no
   I/O, in RVPresentation or next to the command.
2. The command writes `screen.render(ink, width:)` through
   `CommandContext.writeStdout`; it picks no colours, escapes or exit numbers.
3. Add `--json` with a `next` object if it reads state.
4. Run `Scripts/preflight.sh`; the `cli-style` ratchet names any drift.
