#!/usr/bin/env bash
# Scripts/release.sh — stage stripped C rv, Swift rv-cli, rvd, and pack bundles.
# Uses clang -Os for the C hook and Scripts/swift-6.4 for SPM products.
# Does not run swift package clean or wipe .build.
# Compatible with macOS /bin/bash 3.2.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

SWIFT_WRAP="$ROOT/Scripts/swift-6.4"
STAGE="${RV_RELEASE_STAGE:-$ROOT/.build/release-stage}"
C_SRC="$ROOT/Sources/rv-c"

usage() {
  cat <<'EOF'
Usage: Scripts/release.sh

  clang -Os the C hook → stage as rv (stripped)
  one swift build -c release (all products) → stage rv-cli, rvd,
    rv-workspace-host (+ rv-pty-claim on Darwin,
    rv-isolation-exec and rv-mcp-custodian on Linux) (strip -x)
  Darwin also stages rv-microvm + rv-guest-relay and rv-macvm +
    rv-macvm-agent (Scripts/build-microvm.sh; needs zig)
  Darwin also assembles RVApprovals.app (rv-mcp-custodian + Info.plist)
  copy *_RVPacks.bundle (or *_RVPacks.resources from a legacy Linux build)
    into .build/release-stage (override with RV_RELEASE_STAGE)

RV_RELEASE_SKIP_C_UNITS=1 skips the C unit run (CI runs it separately).
RV_RELEASE_SIGN=1 runs Scripts/sign-macos.sh on the Darwin stage (Developer
ID identity from the login keychain; see its --help for the environment);
RV_RELEASE_SIGN=dry-run prints its commands. Unset leaves the stage unsigned.
RV_CUSTODIAN_PROVISIONING_PROFILE (Developer ID profile for the App ID
dev.rv.mcp-custodian, created once in the Apple Developer portal) is passed
through to sign-macos.sh; without it RVApprovals.app is left unsigned.
Does not write $HOME/.local/bin.
C is not an SPM product. SPM product rv stays the Swift operator (rv-cli).
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf "release: unknown option %s\n" "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

case "${RV_RELEASE_SIGN:-}" in
  ""|1|dry-run) ;;
  *)
    printf 'release: RV_RELEASE_SIGN must be 1 or dry-run, not %s\n' "$RV_RELEASE_SIGN" >&2
    exit 2
    ;;
esac

OS="$(uname -s)"
ARCH="$(uname -m)"
CLANG_OS_FLAGS=()
case "$OS" in
  Darwin)
    if [[ "$ARCH" != "arm64" ]]; then
      printf "release: Apple Silicon only\n" >&2
      exit 1
    fi
    CLANG_OS_FLAGS=(-arch arm64 -mmacosx-version-min=15.0 -framework Security -framework CoreFoundation)
    ;;
  Linux)
    case "$ARCH" in
      aarch64|x86_64) ;;
      *)
        printf "release: Linux aarch64 or x86_64 only\n" >&2
        exit 1
        ;;
    esac
    ;;
  *)
    printf "release: macOS 15 Apple Silicon, or Linux aarch64/x86_64\n" >&2
    exit 1
    ;;
esac

if [[ ! -x "$SWIFT_WRAP" ]]; then
  printf "release: missing executable %s\n" "$SWIFT_WRAP" >&2
  exit 1
fi

# The test owner presence (docs/security/test-owner-presence.md) is compiled
# only into debug builds, so `-c release` below never contains it. Refuse
# the variable anyway: a release is never made by a build meant for tests.
if [[ -n "${RV_TEST_OWNER_PRESENCE:-}" ]]; then
  printf 'release: RV_TEST_OWNER_PRESENCE is set; it is for test builds only, unset it\n' >&2
  exit 1
fi

if [[ -z "$STAGE" || "$STAGE" == "/" || "$STAGE" == "$ROOT" ]]; then
  printf "release: refusing unsafe stage path %s\n" "${STAGE:-<empty>}" >&2
  exit 1
fi

if [[ ! -f "$C_SRC/rv.c" ]]; then
  printf "release: missing C hook sources in %s\n" "$C_SRC" >&2
  exit 1
fi

if [[ "${RV_RELEASE_SKIP_C_UNITS:-0}" != "1" ]]; then
  bash "$C_SRC/tests/run.sh"
else
  printf "release: skipping C units (RV_RELEASE_SKIP_C_UNITS=1)\n" >&2
fi

rm -rf "$STAGE"
mkdir -p "$STAGE"

clang -Os "${CLANG_OS_FLAGS[@]}" -std=c11 -Wall \
  -I "$C_SRC" \
  -o "$STAGE/rv" \
  "$C_SRC/json_escape.c" \
  "$C_SRC/json_reply.c" \
  "$C_SRC/daemon_trust.c" \
  "$C_SRC/hook_fallback.c" \
  "$C_SRC/observe_gate.c" \
  "$C_SRC/local_eval.c" \
  "$C_SRC/rvd_state.c" \
  "$C_SRC/rv.c"
chmod 755 "$STAGE/rv"
if [[ "$OS" == "Darwin" ]]; then
  strip -x "$STAGE/rv"
  if otool -L "$STAGE/rv" | grep -E 'Frameworks/Foundation\.framework|CFNetwork' >/dev/null; then
    printf "release: C rv must not link Foundation or CFNetwork\n" >&2
    otool -L "$STAGE/rv" >&2
    exit 1
  fi
else
  strip "$STAGE/rv"
fi

# One build for every product. SPM honors only one --product per
# invocation, so separate calls re-plan each time; the staging below
# copies out just the products it needs.
set +e
"$SWIFT_WRAP" build -c release
build_st=$?
set -e
if [[ "$build_st" -ne 0 ]]; then
  printf "release: swift build -c release failed (exit %s)\n" "$build_st" >&2
  printf "Staged C rv at %s/rv (Swift products pending)\n" "$STAGE" >&2
  ls -l "$STAGE/rv" >&2
  if [[ "$OS" == "Darwin" ]]; then
    otool -L "$STAGE/rv" >&2
  fi
  exit "$build_st"
fi
BIN_DIR="$("$SWIFT_WRAP" build -c release --show-bin-path)"
if [[ ! -x "$BIN_DIR/rv" ]]; then
  printf "release: expected executable rv in %s\n" "$BIN_DIR" >&2
  exit 1
fi
cp "$BIN_DIR/rv" "$STAGE/rv-cli"
chmod 755 "$STAGE/rv-cli"
strip -x "$STAGE/rv-cli"

# Contained Linux launches require this trusted sibling before any agent work.
if [[ "$OS" == "Linux" ]]; then
  if [[ ! -x "$BIN_DIR/rv-isolation-exec" ]]; then
    printf "release: expected executable rv-isolation-exec in %s\n" "$BIN_DIR" >&2
    exit 1
  fi
  cp "$BIN_DIR/rv-isolation-exec" "$STAGE/rv-isolation-exec"
  chmod 755 "$STAGE/rv-isolation-exec"
  strip "$STAGE/rv-isolation-exec"
  # The approvals custodian: `sudo rv mcp custodian install` copies it
  # from beside rv (docs/security/mcp-linux-custodian.md).
  if [[ ! -x "$BIN_DIR/rv-mcp-custodian" ]]; then
    printf "release: expected executable rv-mcp-custodian in %s\n" "$BIN_DIR" >&2
    exit 1
  fi
  cp "$BIN_DIR/rv-mcp-custodian" "$STAGE/rv-mcp-custodian"
  chmod 755 "$STAGE/rv-mcp-custodian"
  strip "$STAGE/rv-mcp-custodian"
fi

if [[ ! -x "$BIN_DIR/rvd" ]]; then
  printf "release: expected executable rvd in %s\n" "$BIN_DIR" >&2
  exit 1
fi
cp "$BIN_DIR/rvd" "$STAGE/rvd"
chmod 755 "$STAGE/rvd"
strip -x "$STAGE/rvd"

# The hook-local door: the C hook runs this sibling only when rvd does not
# answer, so a down rvd no longer stops every call it could decide.
if [[ ! -x "$BIN_DIR/rv-hook-local" ]]; then
  printf "release: expected executable rv-hook-local in %s\n" "$BIN_DIR" >&2
  exit 1
fi
cp "$BIN_DIR/rv-hook-local" "$STAGE/rv-hook-local"
chmod 755 "$STAGE/rv-hook-local"
strip -x "$STAGE/rv-hook-local"

if [[ ! -x "$BIN_DIR/rv-workspace-host" ]]; then
  printf "release: expected executable rv-workspace-host in %s\n" "$BIN_DIR" >&2
  exit 1
fi
cp "$BIN_DIR/rv-workspace-host" "$STAGE/rv-workspace-host"
chmod 755 "$STAGE/rv-workspace-host"
strip -x "$STAGE/rv-workspace-host"

# Contained Darwin PTY launches exec this sibling before sandbox-exec.
# The host looks it up next to its own binary. Do not ship the host without it.
if [[ "$OS" == "Darwin" ]]; then
  if [[ ! -x "$BIN_DIR/rv-pty-claim" ]]; then
    printf "release: expected executable rv-pty-claim in %s\n" "$BIN_DIR" >&2
    exit 1
  fi
  cp "$BIN_DIR/rv-pty-claim" "$STAGE/rv-pty-claim"
  chmod 755 "$STAGE/rv-pty-claim"
  strip -x "$STAGE/rv-pty-claim"

  # VM launch backends, next to the host that execs them:
  # `--microvm` (rv-microvm and the static Linux rv-guest-relay; needs zig)
  # and `--macvm` (rv-macvm and the rv-macvm-agent it installs in guests).
  "$ROOT/Scripts/build-microvm.sh" "$STAGE" release

  # Bench/diagnostics CLI for the Laya judge bundles (CoreML; Darwin only).
  if [[ ! -x "$BIN_DIR/rv-judge" ]]; then
    printf "release: expected executable rv-judge in %s\n" "$BIN_DIR" >&2
    exit 1
  fi
  cp "$BIN_DIR/rv-judge" "$STAGE/rv-judge"
  chmod 755 "$STAGE/rv-judge"
  strip -x "$STAGE/rv-judge"

  # The MCP approvals custodian ships only inside its app bundle: the
  # data-protection keychain requires the bundle's provisioning profile and
  # keychain-access-groups entitlement (see Scripts/sign-macos.sh --help).
  if [[ ! -x "$BIN_DIR/rv-mcp-custodian" ]]; then
    printf "release: expected executable rv-mcp-custodian in %s\n" "$BIN_DIR" >&2
    exit 1
  fi
  CUSTODIAN_APP="$STAGE/RVApprovals.app"
  rm -rf "$CUSTODIAN_APP"
  mkdir -p "$CUSTODIAN_APP/Contents/MacOS"
  cp "$BIN_DIR/rv-mcp-custodian" "$CUSTODIAN_APP/Contents/MacOS/rv-mcp-custodian"
  chmod 755 "$CUSTODIAN_APP/Contents/MacOS/rv-mcp-custodian"
  strip -x "$CUSTODIAN_APP/Contents/MacOS/rv-mcp-custodian"
  cp "$ROOT/Scripts/custodian/Info.plist" "$CUSTODIAN_APP/Contents/Info.plist"

  # rv.app inside it shows rv's pop-ups and banners (Sources/rv-notice).
  # macOS takes their name and icon from the bundle, so it must be one.
  if [[ ! -x "$BIN_DIR/rv-notice" ]]; then
    printf "release: expected executable rv-notice in %s\n" "$BIN_DIR" >&2
    exit 1
  fi
  NOTICE_APP="$CUSTODIAN_APP/Contents/Helpers/rv.app"
  mkdir -p "$NOTICE_APP/Contents/MacOS" "$NOTICE_APP/Contents/Resources"
  cp "$BIN_DIR/rv-notice" "$NOTICE_APP/Contents/MacOS/rv-notice"
  chmod 755 "$NOTICE_APP/Contents/MacOS/rv-notice"
  strip -x "$NOTICE_APP/Contents/MacOS/rv-notice"
  # macOS draws an app stamped with an old SDK in that SDK's look, and the
  # Swift toolchain stamps the deployment target. Stamp the SDK really used.
  vtool -set-build-version macos 15.0 "$(xcrun --show-sdk-version)" -replace \
    -output "$NOTICE_APP/Contents/MacOS/rv-notice" "$NOTICE_APP/Contents/MacOS/rv-notice"
  cp "$ROOT/Scripts/notice/Info.plist" "$NOTICE_APP/Contents/Info.plist"
  cp "$ROOT/Scripts/notice/AppIcon.icns" "$NOTICE_APP/Contents/Resources/AppIcon.icns"
  if otool -L "$NOTICE_APP/Contents/MacOS/rv-notice" | grep -q 'libswiftCompatibilitySpan.dylib'; then
    printf 'release: rv-notice must not need libswiftCompatibilitySpan.dylib\n' >&2
    exit 1
  fi

  needs_span=0
  for staged in "$STAGE/rv-cli" "$STAGE/rvd" "$STAGE/rv-hook-local" "$STAGE/rv-workspace-host" "$STAGE/rv-pty-claim" "$STAGE/rv-judge" "$CUSTODIAN_APP/Contents/MacOS/rv-mcp-custodian"; do
    if otool -L "$staged" | grep -q 'libswiftCompatibilitySpan.dylib'; then
      needs_span=1
    fi
  done
  if [[ "$needs_span" -eq 1 ]]; then
    runtime_resource="$("$SWIFT_WRAP" -print-target-info | python3 -c 'import json,sys; print(json.load(sys.stdin)["paths"]["runtimeResourcePath"])')"
    swift_lib_root="$(cd "$(dirname "$runtime_resource")" && pwd)"
    span_runtime=""
    for candidate in "$swift_lib_root"/swift-*/macosx/libswiftCompatibilitySpan.dylib; do
      [[ -f "$candidate" ]] || continue
      span_runtime="$candidate"
      break
    done
    if [[ -z "$span_runtime" ]]; then
      printf 'release: Swift binaries require libswiftCompatibilitySpan.dylib, but it is missing from the Swift toolchain\n' >&2
      exit 1
    fi
    cp "$span_runtime" "$STAGE/libswiftCompatibilitySpan.dylib"
    chmod 755 "$STAGE/libswiftCompatibilitySpan.dylib"
    for staged in "$STAGE/rv-cli" "$STAGE/rvd" "$STAGE/rv-hook-local" "$STAGE/rv-workspace-host" "$STAGE/rv-pty-claim" "$STAGE/rv-judge"; do
      if ! otool -L "$staged" | grep -q 'libswiftCompatibilitySpan.dylib'; then
        continue
      fi
      if ! otool -l "$staged" | grep -A3 'cmd LC_RPATH' | grep -Fq 'path @loader_path '; then
        install_name_tool -add_rpath @loader_path "$staged"
      fi
    done
    # The custodian resolves @loader_path inside its bundle, so it needs its
    # own copy of the span runtime when it links one.
    if otool -L "$CUSTODIAN_APP/Contents/MacOS/rv-mcp-custodian" | grep -q 'libswiftCompatibilitySpan.dylib'; then
      cp "$span_runtime" "$CUSTODIAN_APP/Contents/MacOS/libswiftCompatibilitySpan.dylib"
      chmod 755 "$CUSTODIAN_APP/Contents/MacOS/libswiftCompatibilitySpan.dylib"
      if ! otool -l "$CUSTODIAN_APP/Contents/MacOS/rv-mcp-custodian" | grep -A3 'cmd LC_RPATH' | grep -Fq 'path @loader_path '; then
        install_name_tool -add_rpath @loader_path "$CUSTODIAN_APP/Contents/MacOS/rv-mcp-custodian"
      fi
    fi
  fi
  # `Claude` on PATH is not always Anthropic's: Meta's installer also
  # claims the name for its launcher. Verify the codesign identity and
  # fall back to Anthropic's versioned install before linking, so the
  # contained `Claude` is never the wrong vendor's binary. Prints the link
  # target stdout, nothing when no verified target exists.
  is_anthropic_claude() {
    # No pipe: grep -q exits early, SIGPIPEs the writer, and pipefail
    # would report failure on a valid match.
    local info
    info="$(codesign -dv "$1" 2>&1 || true)"
    [[ "$info" == *"Identifier=com.anthropic.claude-code"* ]]
  }
  resolve_anthropic_claude() {
    local candidate resolved versions latest entry
    candidate="$(command -v claude 2>/dev/null || true)"
    if [[ -n "$candidate" ]]; then
      resolved="$candidate"
      if [[ -L "$candidate" ]]; then
        resolved="$(readlink "$candidate" || true)"
        [[ -z "$resolved" ]] && return 1
        case "$resolved" in
          /*) ;;
          *) resolved="$(cd "$(dirname "$candidate")" && pwd)/$resolved" ;;
        esac
      fi
      if [[ -f "$resolved" ]] && is_anthropic_claude "$resolved"; then
        printf '%s\n' "$candidate"
        return 0
      fi
      printf 'release: ignoring non-Anthropic claude on PATH: %s\n' "$candidate" >&2
    fi
    versions="$HOME/.local/share/claude/versions"
    if [[ -d "$versions" ]]; then
      latest=""
      for entry in "$versions"/*; do
        [[ -f "$entry" && -x "$entry" ]] || continue
        if [[ -z "$latest" || "$entry" -nt "$latest" ]]; then
          latest="$entry"
        fi
      done
      if [[ -n "$latest" ]] && is_anthropic_claude "$latest"; then
        printf 'release: linking claude to versioned install: %s\n' "$latest" >&2
        printf '%s\n' "$latest"
        return 0
      fi
    fi
    if [[ -x /opt/homebrew/bin/claude ]] && is_anthropic_claude /opt/homebrew/bin/claude; then
      printf '%s\n' /opt/homebrew/bin/claude
      return 0
    fi
    return 1
  }
  # Agent CLIs for contained shells: one symlink per installed agent. The
  # host resolves these per spawn and grants exactly the targets, so a
  # missing agent degrades to command-not-found instead of failing the run.
  # Never ship the retired guidance shims.
  rm -rf "$STAGE/rv-agent-shims"
  rm -rf "$STAGE/rv-agent-bin"
  mkdir -p "$STAGE/rv-agent-bin"
  for agent in claude codex muse opencode node; do
    if [[ "$agent" == "claude" ]]; then
      target="$(resolve_anthropic_claude || true)"
      if [[ -z "$target" ]]; then
        printf 'release: agent claude has no verified Anthropic target, skipping contained link\n' >&2
        continue
      fi
    else
      target="$(command -v "$agent" 2>/dev/null || true)"
      if [[ -z "$target" ]]; then
        printf 'release: agent %s not on PATH, skipping contained link\n' "$agent" >&2
        continue
      fi
    fi
    ln -s "$target" "$STAGE/rv-agent-bin/$agent"
  done
fi

copied=0
# SwiftPM 6.4 emits *_RVPacks.bundle everywhere; the legacy native build
# system emits *_RVPacks.resources on Linux. Copy whichever exists.
# Bundle.module looks next to the relocated binary, then a baked .build path.
for bundle in "$BIN_DIR"/*_RVPacks.bundle "$BIN_DIR"/*_RVPacks.resources; do
  [[ -d "$bundle" ]] || continue
  name="$(basename "$bundle")"
  rm -rf "${STAGE:?}/$name"
  cp -R "$bundle" "$STAGE/$name"
  copied=1
done

if [[ "$copied" -eq 0 ]]; then
  printf "release: no *_RVPacks.bundle or *_RVPacks.resources next to products in %s\n" "$BIN_DIR" >&2
  exit 1
fi

if [[ "$OS" == "Linux" ]]; then
  # The Swift products link the toolchain runtime dynamically (their RUNPATH
  # names the toolchain dir plus $ORIGIN). Curl-install machines have no
  # toolchain, so stage the loader closure beside the binaries: ldd on the
  # build runner resolves it, and every non-system path ships. Dereference:
  # DT_NEEDED names the unversioned file, which is often a symlink.
  staged_libs=0
  for staged in "$STAGE/rv-cli" "$STAGE/rvd" "$STAGE/rv-hook-local" "$STAGE/rv-workspace-host" "$STAGE/rv-isolation-exec" \
    "$STAGE/rv-mcp-custodian"; do
    while IFS= read -r line; do
      case "$line" in
        *" => "*) ;;
        *) continue ;;
      esac
      path="${line#* => }"
      path="${path%% *}"
      case "$path" in
        ""|/lib*|/usr/lib*) continue ;;
      esac
      base="$(basename "$path")"
      if [[ ! -f "$STAGE/$base" ]]; then
        cp -L "$path" "$STAGE/$base"
        chmod 755 "$STAGE/$base"
        staged_libs=$((staged_libs + 1))
      fi
    done < <(ldd "$staged" 2>/dev/null || true)
  done
  if [[ "$staged_libs" -eq 0 ]]; then
    printf 'release: no Swift runtime libraries resolved for the Linux stage\n' >&2
    exit 1
  fi
  printf 'release: staged %s Swift runtime libraries\n' "$staged_libs" >&2
  ls "$STAGE"/*.so >&2
fi

if [[ "$OS" == "Darwin" ]]; then
  for staged in "$STAGE/rv" "$STAGE/rv-cli" "$STAGE/rvd" "$STAGE/rv-workspace-host"; do
    show="$(vtool -show-build "$staged")"
    printf '%s\n' "$show" | grep -q 'minos 15.0' || {
      printf 'release: %s minos is not 15.0\n%s\n' "$staged" "$show" >&2
      exit 1
    }
  done
  if otool -L "$STAGE/rv-cli" | grep -E 'libswiftCore|FoundationModels' | grep -q '@rpath'; then
    printf 'release: rv-cli must link the OS Swift runtime, not an @rpath toolchain\n' >&2
    otool -L "$STAGE/rv-cli" >&2
    exit 1
  fi
  if nm -u "$STAGE/rv-cli" | grep -q '_swift_initBorrow'; then
    printf 'release: rv-cli references _swift_initBorrow, unavailable on macOS 26\n' >&2
    exit 1
  fi
fi

# No staged binary may carry the test owner presence.
bash "$ROOT/Scripts/check-no-test-owner-presence.sh" "$STAGE"

# Signing is the last write to the stage: strip and install_name_tool above
# would invalidate a signature.
if [[ -n "${RV_RELEASE_SIGN:-}" ]]; then
  if [[ "$OS" != "Darwin" ]]; then
    printf 'release: RV_RELEASE_SIGN applies to macOS stages only; leaving %s unsigned\n' "$STAGE" >&2
  elif [[ "$RV_RELEASE_SIGN" == "dry-run" ]]; then
    bash "$ROOT/Scripts/sign-macos.sh" --dry-run "$STAGE"
  else
    bash "$ROOT/Scripts/sign-macos.sh" "$STAGE"
  fi
fi

printf "Staged %s\n" "$STAGE"
ls -l "$STAGE/rv" "$STAGE/rv-cli" "$STAGE/rvd" "$STAGE/rv-workspace-host"
if [[ "$OS" == "Darwin" ]]; then
  ls -l "$STAGE/rv-pty-claim"
fi
for bundle in "$STAGE"/*_RVPacks.bundle "$STAGE"/*_RVPacks.resources; do
  [[ -d "$bundle" ]] || continue
  ls -ld "$bundle"
  du -sh "$bundle"
done
