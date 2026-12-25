# Fuzzing

rv fuzzes the parsers that see attacker-shaped bytes first, and the
secret gateway's rewrites of them:

| Harness | Parser | In-suite twin |
| --- | --- | --- |
| `rv-fuzz-gateway-request` (`Fuzz/GatewayRequest`) | Secret gateway request head, route, body framing, socket head/chunk reader | `RVIsolationTests` `GatewayRequestFuzzTests` |
| `rv-fuzz-tls-client-hello` (`Fuzz/TLSClientHello`) | Egress proxy ClientHello record reader, SNI `tlsServerName`, `checkSNI`, CONNECT / absolute-URI request lines | `RVIsolationTests` `ClientHelloFuzzTests` |
| `rv-fuzz-normalize` (`Fuzz/Normalize`) | `Normalize`, pin `evaluate`, and the door `evaluateWithSemantics` over day-one packs | `RVCorpusTests` `NormalizeFuzzTests` |
| `rv-fuzz-shell-parse` (`Fuzz/ShellParse`) | The typed shell parse `ShellSyntax.parse` (RVDomain), its word readings and its canonical render | `RVCorpusTests` `ShellParseFuzzTests` |
| `rv-fuzz-mcp-json` (`Fuzz/MCPJSON`) | MCP gateway line framing (`MCPGatewayRuntime.readLines`) and `JSONValue.parse` (`JSONSpellingParser`) in the gateway, `mcp.json`, and lenient host-config modes | `RVMCPTests` `MCPJSONFuzzTests` |
| `rv-fuzz-secret-rewrite` (`Fuzz/SecretRewrite`) | Secret gateway placeholder substitution (header, Basic user and password, path, query) and the streaming response scrubber | `RVIsolationTests` `SecretRewriteFuzzTests` |
| `rv-fuzz-procfs` (`Fuzz/ProcFS`) | The Linux `/proc` readers behind the secrets gateway's peer binding (`ProcFSParse`): `stat`, `status`, `net/tcp` and `tcp6`, `mountinfo`, an io_uring `fdinfo`, `fd` links | `RVIsolationTests` `ProcFSFuzzTests` |
| `rv-fuzz-guest-frames` (`Fuzz/GuestFrames`, Linux only) | What a Linux box's VM sends rv about a command (`GuestFrameDecoder`, `GuestCommandState`) | `RVFirecrackerTests` `GuestFramesFuzzTests` |
| `rv-fuzz-folder-share` (`Fuzz/FolderShare`, Linux only) | The file requests a Linux box's VM sends for the folder with Claude's login (`FuseRequest`, `SharedFolder`) | `RVFirecrackerTests` `FolderShareFuzzTests` |
| `rv-fuzz-chook` (`Fuzz/CHook`, C, built by `Fuzz/CHook/build.sh`) | The C hook's parsers: rvd's reply (`rv_parse_hook_reply`), JSON escape and unescape, the daemon-down `config.json` guard-mode read (`rv_guard_config_observes`) and the passwd first name in the stop text | `Sources/rv-c/tests/run.sh` (also under ASan + UBSan with `RV_C_SANITIZE=1`) |

Each harness traps on a crash and on a broken invariant: a parsed gateway
head must reparse to itself and its route must stay on the binding's host;
a server name must not change when bytes follow the record; a command past
the byte cap is indeterminate; and a denied command on line one stays
non-allow whatever later lines hold (bash runs line one before it parses
line two). The shell parse must keep every span inside the input, cap each
word's readings, and, when it read the whole command, render to a fixed
point that reads back with no syntax or budget site.

An accepted MCP JSON document must serialise to one line and parse back
to an equal value that serialises identically, a stricter parse mode's
acceptance implies a looser one's, and `readLines` must deliver exactly
the LF-framed lines. A substituted secret must leave the request's shape
alone (no CR, LF or NUL in a header, no new path segment or `..`, the
same query separators and Basic user/password split), and for any
chunking of a body holding the secret raw, percent-encoded,
JSON-escaped, in base64 or base64url at any alignment, or in hex, the
scrubbed output must not hold that form.

The `/proc` readers take text that other processes partly choose (a
process name, a mount point, a file path). Whatever a name holds, the
`stat` fields after it are the kernel's, and a `stat` cut short is
refused; a `Name:` cannot supply the uids; a socket table reads the same
on either byte order but for its address words, a match is the one held
client row beside the gateway's own, row order does not matter, and one
more row can only turn a match into "cannot tell", never into another
socket; a mount elsewhere cannot make a `/proc` that hides processes read
as one that shows them; and a path registered with an io_uring instance
is one entry that never reads as a socket.

The box VM's frames come from a guest an agent may have taken over. For
any bytes and any split of them the frames read the same, nothing is
output before the command runs or after it ended, no more stdin is taken
than was sent, and rv holds at most one frame.

The C hook harness checks that a decoded reply keeps its id and version
fields NUL-terminated inside their buffers; that escaping valid UTF-8
gives the length it promised, holds no raw control byte, refuses a
destination one byte short and unescapes back to the input (invalid
UTF-8 is always refused); that a guard-mode read is only ever 0 or 1 and
a missing host is enforce; and that an accepted passwd name is 1 to 32
bytes with no comma or space.

## In the test suite

The twins are seeded, fixed-iteration mutation runs over the corpora in
`Tests/RVEngineTests/Fixtures/corpus`, generated ClientHellos, and each
harness's `seeds`. `SecretRewriteFuzzTests` decodes the same input
layout as its harness and draws the same choices from it, so a libFuzzer
crash file replays through `SecretRewriteFuzzTests.violations(_:)`;
`ProcFSFuzzTests` holds the same properties as its harness and replays one
the same way. They
run with `swift test` on every platform and finish in seconds. For a longer
or different run:

```sh
RV_FUZZ_SEED=42 RV_FUZZ_ITERATIONS=200000 swift test --filter 'Fuzz'
```

A failure message names the seed and the input as `base64:…`.

The mutator, budget and generator are shared: `FuzzMutator`, `FuzzBudget`
and `SplitMix64` in `Tests/RVTestLaws` (preflight `one-test-rng` refuses a
private generator in a test). Property tests that are not byte fuzzing use
`Gen`, `Shrink` and `Property.counterexample` from the same target, which
shrink a failure to a smallest input before reporting it.

## libFuzzer

The C hook harness is plain clang (needs compiler-rt; on Ubuntu
`libclang-rt-18-dev`):

```sh
Fuzz/CHook/build.sh                     # prints .build/fuzz-chook/rv-fuzz-chook
mkdir -p .build/fuzz-corpus/chook && cp Fuzz/CHook/seeds/* .build/fuzz-corpus/chook/
.build/fuzz-chook/rv-fuzz-chook .build/fuzz-corpus/chook -max_len=8192 -dict=Fuzz/CHook/c.dict -max_total_time=60
```

CI keeps its corpus between runs and fuzzes it 5 minutes in the weekly
run. The Swift harnesses below run two minutes from seeds, normalize five.

The harnesses are only in the package graph when `RV_FUZZ=1`. They need a
toolchain that ships the libFuzzer runtime:

- Linux: the swift.org Swift 6.4 tarball does.
- macOS: the swift.org 6.4 `.xctoolchain` does (`libclang_rt.fuzzer_osx.a`);
  Xcode's toolchain does not. Use `Scripts/swift-6.4`, and set `SDKROOT`
  so the swift.org driver finds the macOS SDK (`ld: library 'c++' not
  found` otherwise).

They use `@testable import`, so build them in debug. Build one product at
a time; `-sanitize=fuzzer` supplies `main`.

```sh
RV_FUZZ=1 SDKROOT="$(xcrun --show-sdk-path)" Scripts/swift-6.4 build \
  --product rv-fuzz-normalize -Xswiftc -sanitize=fuzzer,address --scratch-path .build/fuzz
mkdir -p .build/fuzz-corpus/normalize
.build/fuzz/debug/rv-fuzz-normalize .build/fuzz-corpus/normalize -max_total_time=60
```

On Linux drop `SDKROOT`. The two `RVIsolation` harnesses run several
hundred thousand inputs a minute; `rv-fuzz-normalize` evaluates every
input twice through both doors and runs a few hundred. Seed its corpus
directory with the `command` strings from
`Tests/RVEngineTests/Fixtures/corpus/*.json` for a faster start (the
workflow's "Seed corpora" step does this); the others start from
`Fuzz/<Harness>/seeds`. Pass the harness's dictionary
(`Fuzz/Normalize/shell.dict`, `Fuzz/GatewayRequest/http.dict`,
`Fuzz/MCPJSON/json.dict`, `Fuzz/SecretRewrite/rewrite.dict`,
`Fuzz/ProcFS/procfs.dict`), and a
`-max_len` past the parser's cap (CI uses 70000 for normalize, so
commands over the 65,536-byte `commandByteCap` are generated, 140000 for
mcp-json, so lines span two 64 KiB reads, 1600 for secret-rewrite,
its whole input layout, and 4096 for procfs, a socket table of a few
dozen rows).

The MCP gateway caps a line at 64 MiB (`MCPGatewayRuntime.maximumLineBytes`),
a constant too large to fuzz. The harness and the `crlf-at-read-boundary`
and `line-past-read-buffer` seeds exercise the same logic scaled down to
the 64 KiB read buffer: a line or a CRLF that straddles two reads.

Leak detection is Linux-only: LeakSanitizer is not supported with
AddressSanitizer on macOS. On Linux, pass
`LSAN_OPTIONS=suppressions=$PWD/Fuzz/lsan.supp`. It suppresses only
`_CFRegularExpressionCreate`: LeakSanitizer reports corelibs Foundation's
ICU regex allocation as leaked even while its `NSRegularExpression` is
alive (the normalize harness's compiled packs, Foundation's pattern cache).
Any other leak fails the run.

Replace `normalize` with `shell-parse`, `gateway-request`, `tls-client-hello`, `mcp-json`,
`secret-rewrite`, or `procfs`. Pass a crash file instead of a directory to replay it:
`.build/fuzz/debug/rv-fuzz-normalize crash-<sha>`.

A crash in gate verdict logic gets a failing regression test first (the
corpus under `Tests/RVEngineTests/Fixtures/corpus` or a case in the twin
suite), then a fix in its own PR.

Past finding: heredoc masking blanked the first occurrence of the body text
anywhere in the command, so `git reset --hard` followed by a heredoc whose
body is `git` was allowed. #543 fixed it;
`NormalizeFuzzTests.heredocBodyRepeatingAnEarlierWordDoesNotHideIt` pins it.

Known gap: path substitution judges the secret value alone, so a secret
that is exactly `.` placed after an agent-written `.` (`/s/KEY/.rvph_…/x`)
yields a `..` segment. `SecretGateway` re-parses the rewritten target with
`GatewayRoute`, which refuses `..`, so it is not forwarded today. Both
`rv-fuzz-secret-rewrite` and `SecretRewriteFuzzTests` skip that one shape;
the disabled `SecretRewriteFuzzTests.dotSecretBesideADotIsRefusedInAPath`
pins it for the fix.

CI runs the harnesses on Linux in the `fuzz` workflow, four at a time: two
minutes each, and five for normalize, which replays its seeds first. It is
not a required check.
