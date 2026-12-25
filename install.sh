#!/bin/sh
# Install rv (C hook), rv-cli, and rvd into $HOME/.local/bin, then run rv setup.
# Darwin: macOS 15 or newer + arm64. Linux: aarch64 or x86_64. No Windows.
# Tests must set HOME to a temp directory.
# Unset RV_INSTALL_BIN downloads a GitHub release into a temp dir, then uses
# the same atomic stage+setup path as a local stage. The release tag is
# resolved once (RV_INSTALL_VERSION pins it, otherwise the /releases/latest
# redirect) and every asset, SHA256SUMS included, comes from that tag. Every
# downloaded asset is checked against SHA256SUMS on all OSes before anything
# is unpacked or staged; RV_INSTALL_SKIP_CHECKSUMS=1 skips that (loudly).
# SHA256SUMS itself must carry a valid SHA256SUMS.sig from rv's release key
# (release_ssh_allowed_signers below); with that pin empty, Linux downloads
# (which have no code signature) only warn that nothing is signed.
# Linux downloads also need glibc 2.35+ (no musl), libcurl and libsqlite3.
# Downloaded macOS files are signature-checked before anything is staged. A
# file counts as signed only with a valid, notarized Developer ID signature
# from the pinned team. Ad-hoc and missing signatures, and Developer ID
# signatures while no team is pinned, are refused (signed_releases=1 below)
# unless RV_INSTALL_ALLOW_UNSIGNED=1. A mix of signed and unsigned never
# installs.
# RV_INSTALL_MODE: unset or `enforce` runs plain `rv setup`. rv 0.4.0 has
# one posture: the old `observe` still runs `rv setup --observe`, which
# installs in that posture and says watch mode is gone (kept so old
# install lines work; not offered). Any other value is refused before
# anything is downloaded or staged.
#
# Output is rv ink, the same look as the Swift half (Sources/RVTheme/Ink.swift,
# Sources/RVCLI/Ink/InkSteps.swift): one grey header line, then one spinner per
# step that becomes `✓ words [time]`. Results go to stdout; refusals (`✕`) and
# warnings (`◐`) go to stderr. Motion (spinner, the ✓ pop, pauses) only when
# stdout is a terminal, TERM is not dumb, and neither CI nor RV_NO_MOTION is
# set (RV_INSTALL_FORCE_PROGRESS=1 forces it); otherwise only finished lines,
# with no escapes, which is what an agent running curl | sh sees. NO_COLOR
# turns colour off.
#
# Contract with `rv setup` (Sources/RVCLI/Commands/SetupCommand.swift): after
# the binaries are in place this script runs (never execs) "$bin/rv" setup
# with RV_FROM_INSTALL=1 (fresh), upgrade (RV_INSTALL_FROM_VERSION=<old>) or
# repair (the same version was already installed: only box parts that never
# landed are downloaded), and
# RV_INSTALL_STARTED_AT=<unix seconds>. Setup prints everything from
# "Starting rvd" on; this script prints nothing after a setup that worked.
# Setup exits 75 when rvd did not answer within 10 s: an upgrade then puts the
# old binaries back (kept aside in $bin/.rv-previous) and restarts the old
# rvd with RV_FROM_INSTALL=rollback.
set -eu

# Taken first, so setup's total time covers the whole install.
if command -v perl >/dev/null 2>&1 && perl -MTime::HiRes=time -e 1 >/dev/null 2>&1; then
  install_started_at="$(perl -MTime::HiRes=time -e 'printf "%.3f", time')"
  clock=perl
else
  install_started_at="$(date +%s)"
  case "$(date +%s%N 2>/dev/null)" in
    *[!0-9]*|'') clock=seconds ;;
    *) clock=gnu ;;
  esac
fi

# Milliseconds since the epoch (whole seconds when no finer clock exists).
now_ms() {
  case "$clock" in
    perl) perl -MTime::HiRes=time -e 'printf "%d", time * 1000' ;;
    gnu)
      now_ns="$(date +%s%N)"
      printf '%s' "${now_ns%??????}"
      ;;
    *) printf '%s' "$(($(date +%s) * 1000))" ;;
  esac
}

# --- rv ink ------------------------------------------------------------------
# Colours are Palette.swift's dark-theme values: silver (grey), command
# (blue), allow (green ✓), mark (amber ◐), deny (red ✕), fact (bold). The
# o_* set paints stdout and the e_* set stderr, each only on a terminal.
ink_set() {
  if [ "$2" = 1 ]; then
    eval "$1_grey=\$(printf '\\033[38;5;244m')"
    eval "$1_blue=\$(printf '\\033[38;5;75m')"
    eval "$1_green=\$(printf '\\033[1;32m')"
    eval "$1_amber=\$(printf '\\033[1;33m')"
    eval "$1_red=\$(printf '\\033[1;31m')"
    eval "$1_bold=\$(printf '\\033[1m')"
    eval "$1_reset=\$(printf '\\033[0m')"
  else
    eval "$1_grey= $1_blue= $1_green= $1_amber= $1_red= $1_bold= $1_reset="
  fi
}

tty_out=0
[ -t 1 ] && tty_out=1
motion=0
if [ -n "${RV_INSTALL_FORCE_PROGRESS:-}" ]; then
  motion=1
elif [ "$tty_out" = 1 ] && [ "${TERM:-}" != "dumb" ]; then
  motion=1
  case "${CI:-}" in ''|false) ;; *) motion=0 ;; esac
  case "${RV_NO_MOTION:-}" in ''|0) ;; *) motion=0 ;; esac
fi
# Motion needs fractional sleep (macOS and GNU have it); without it, none.
frac_sleep=0
if sleep 0.01 >/dev/null 2>&1; then
  frac_sleep=1
fi
[ "$frac_sleep" = 1 ] || motion=0
colour_ok=0
if [ -z "${NO_COLOR+set}" ] && [ "${TERM:-}" != "dumb" ]; then
  colour_ok=1
fi
out_colour=0
err_colour=0
if [ "$colour_ok" = 1 ] && { [ "$tty_out" = 1 ] || [ -n "${RV_INSTALL_FORCE_PROGRESS:-}" ]; }; then
  out_colour=1
fi
if [ "$colour_ok" = 1 ] && [ -t 2 ]; then
  err_colour=1
fi
ink_set o "$out_colour"
ink_set e "$err_colour"
o_grey=${o_grey-} o_blue=${o_blue-} o_green=${o_green-} o_amber=${o_amber-} o_red=${o_red-} o_bold=${o_bold-} o_reset=${o_reset-}
e_grey=${e_grey-} e_blue=${e_blue-} e_green=${e_green-} e_amber=${e_amber-} e_red=${e_red-} e_bold=${e_bold-} e_reset=${e_reset-}

# A pause from InkSteps (seconds), only with motion.
pause() {
  if [ "$motion" = 1 ]; then sleep "$1"; fi
}

# "0.370" for 370 ms.
ms_as_seconds() {
  printf '%d.%03d' "$(($1 / 1000))" "$(($1 % 1000))"
}

# Ink.timing: [12ms] under a tenth of a second, [0.6s] under ten, [14s]
# under a minute, [2m 05s] past it.
timing() {
  if [ "$1" -lt 100 ]; then
    printf '[%dms]' "$1"
  elif [ "$1" -lt 10000 ]; then
    tenths=$((($1 + 50) / 100))
    printf '[%d.%ds]' "$((tenths / 10))" "$((tenths % 10))"
  else
    whole=$((($1 + 500) / 1000))
    if [ "$whole" -lt 60 ]; then
      printf '[%ds]' "$whole"
    else
      printf '[%dm %02ds]' "$((whole / 60))" "$((whole % 60))"
    fi
  fi
}

# Megabytes as the mockup writes them: 38, or 4.2 under ten.
megabytes() {
  if [ "$1" -lt 10000000 ]; then
    tenths=$((($1 + 50000) / 100000))
    printf '%d.%d' "$((tenths / 10))" "$((tenths % 10))"
  else
    printf '%d' "$((($1 + 500000) / 1000000))"
  fi
}

# ~/.zshrc for $HOME/.zshrc.
tilde() {
  case "$1" in
    "$HOME") printf '~' ;;
    "$HOME"/*) printf '\176/%s' "${1#"$HOME"/}" ;;
    *) printf '%s' "$1" ;;
  esac
}

# A finished line on stdout, then the mockup's pause (a blank line is
# quicker). Blank lines only on a terminal: a log or an agent gets the
# lines alone.
say() {
  if [ -z "$1" ]; then
    [ "$tty_out" = 1 ] || [ "$motion" = 1 ] || return 0
    printf '\n'
    pause 0.06
    return 0
  fi
  printf '%s\n' "$1"
  pause 0.11
}

# A grey detail line under a step, indented two spaces.
say_detail() {
  dirty=1
  say "$lead  $o_grey$1$o_reset"
}

# One spinner at a time. The work runs in this shell; the spinner is a
# background subshell redrawing `⠋ text…` every 80 ms (Ink.spinnerFrames)
# until step_end stops it. $spin_note holds a grey tail the spinner shows
# (download progress), rewritten by the work.
spin_pid=""
spin_note=""
# The bold look (fresh installs): steps indent two, the guard's spinner
# carries a bar, and a finished step's words sit in a 24-wide column. Any
# line install.sh can't count (a warning) makes the screen "dirty": rv
# then leaves the lines above its own alone.
bold=0
lead=""
dirty=0
step_open=0
step_t0=0
step_text=""
# Lines held while a spinner owns the terminal, printed after its last line.
held_out=""
held_err=""
# What the bold look painted below its header: rows and finished steps.
# rv folds them into its verdict (RV_INSTALL_PAINTED).
rows_painted=0
steps_painted=0

step_begin() {
  step_text="$1"
  step_open=1
  step_t0="$(now_ms)"
  [ "$motion" = 1 ] || return 0
  if [ -z "$spin_note" ]; then
    spin_note="$(mktemp "${TMPDIR:-/tmp}/rv-install-note.XXXXXX" 2>/dev/null)" || spin_note=""
  fi
  [ -z "$spin_note" ] || : > "$spin_note"
  (
    trap - EXIT INT TERM
    frame_index=0
    while :; do
      case $((frame_index % 10)) in
        0) frame='⠋' ;; 1) frame='⠙' ;; 2) frame='⠹' ;; 3) frame='⠸' ;; 4) frame='⠼' ;;
        5) frame='⠴' ;; 6) frame='⠦' ;; 7) frame='⠧' ;; 8) frame='⠇' ;; *) frame='⠏' ;;
      esac
      note=""
      if [ -n "$spin_note" ] && [ -s "$spin_note" ]; then
        note="$(cat "$spin_note" 2>/dev/null)"
      fi
      if [ "$bold" = 1 ] && [ -n "$note" ]; then
        # The bar draws its own colours.
        printf '\r\033[2K%s%s%s%s %-20s%s' "$lead" "$o_blue" "$frame" "$o_reset" "$step_text" "$note"
      else
        [ -z "$note" ] || note=" $o_grey$note$o_reset"
        printf '\r\033[2K%s%s%s%s %s%s…%s%s' "$lead" "$o_blue" "$frame" "$o_reset" "$step_text" "$o_grey" "$o_reset" "$note"
      fi
      frame_index=$((frame_index + 1))
      sleep 0.08
    done
  ) &
  spin_pid=$!
}

# The note after the spinner's text, e.g. `21 of 38 MB`.
spin_say() {
  [ -n "$spin_pid" ] && [ -n "$spin_note" ] || return 0
  printf '%s' "$1" > "$spin_note" 2>/dev/null || :
}

spin_stop() {
  [ -n "$spin_pid" ] || return 0
  kill "$spin_pid" 2>/dev/null || :
  wait "$spin_pid" 2>/dev/null || :
  spin_pid=""
  printf '\r\033[2K'
}

# Milliseconds the open step's work took.
step_worked() {
  worked=$(($(now_ms) - step_t0))
  [ "$worked" -ge 0 ] || worked=0
  printf '%s' "$worked"
}

# Every step's spinner stays at least 450 ms (InkMotion.minimumStepNs), so
# an instant step still reads as a step and never flashes past.
step_hold() {
  [ "$motion" = 1 ] || return 0
  [ "$1" -lt 450 ] || return 0
  sleep "$(ms_as_seconds $((450 - $1)))"
}

flush_held() {
  if [ -n "$held_out" ]; then
    rows_painted=$((rows_painted + $(printf '%s' "$held_out" | wc -l)))
    printf '%s' "$held_out"
    held_out=""
    pause 0.11
  fi
  if [ -n "$held_err" ]; then
    printf '%s' "$held_err" >&2
    held_err=""
    pause 0.11
  fi
}

# step_done WORDS [GREY]: the spinner becomes `✓ WORDS GREY [time]`. The ✓
# lands grey, then turns green 70 ms later (the pop); the next step waits
# 140 ms. The time is the work's own, not the padding.
step_done() {
  worked="$(step_worked)"
  step_hold "$worked"
  spin_stop
  done_tail=" $o_grey${2:+$2 }$(timing "$worked")$o_reset"
  done_words="$1"
  if [ "$bold" = 1 ]; then
    done_words="$(printf '%-23s' "$1")"
  fi
  if [ "$motion" = 1 ]; then
    printf '%s%s✓%s %s%s' "$lead" "$o_grey" "$o_reset" "$done_words" "$done_tail"
    sleep 0.07
    printf '\r\033[2K'
  fi
  printf '%s%s✓%s %s%s\n' "$lead" "$o_green" "$o_reset" "$done_words" "$done_tail"
  rows_painted=$((rows_painted + 1))
  steps_painted=$((steps_painted + 1))
  step_open=0
  flush_held
  pause 0.14
}

# step_watch WORDS: the step ended, but something needs the person (◐).
step_watch() {
  worked="$(step_worked)"
  step_hold "$worked"
  spin_stop
  printf '%s%s◐%s %s\n' "$lead" "$o_amber" "$o_reset" "$1"
  dirty=1
  step_open=0
  flush_held
  pause 0.14
}

# A detail for stdout that waits for the open step's line.
detail_later() {
  if [ "$step_open" = 1 ]; then
    held_out="$held_out  $o_grey$1$o_reset
"
  else
    say_detail "$1"
  fi
}

# warn TEXT [DETAIL...]: `◐ TEXT` on stderr, grey details under it. Inside a
# step it waits for the step's own line.
warn() {
  dirty=1
  warned="$lead${e_amber}◐$e_reset $1
"
  shift
  for warn_detail in "$@"; do
    warned="$warned  $e_grey$warn_detail$e_reset
"
  done
  if [ "$step_open" = 1 ]; then
    held_err="$held_err$warned"
  else
    printf '%s' "$warned" >&2
    pause 0.11
  fi
}

# fail TEXT [DETAIL...]: the open step (if any) ends in `✕ TEXT` on stderr,
# grey details under it. Callers add hints and exit.
fail() {
  if [ "$step_open" = 1 ]; then
    step_hold "$(step_worked)"
    spin_stop
    step_open=0
  fi
  # What the step held (a warning it met on the way) came first.
  flush_held
  printf '%s%s✕%s %s\n' "$lead" "$e_red" "$e_reset" "$1" >&2
  shift
  for fail_detail in "$@"; do
    printf '  %s%s%s\n' "$e_grey" "$fail_detail" "$e_reset" >&2
  done
}

# `> words command` on stderr: grey >, the command blue.
hint() {
  if [ -n "$2" ]; then
    printf '%s>%s %s%s%s%s\n' "$e_grey" "$e_reset" "${1:+$1 }" "$e_blue" "$2" "$e_reset" >&2
  else
    printf '%s>%s %s\n' "$e_grey" "$e_reset" "$1" >&2
  fi
}

# refuse TEXT [DETAIL...]: ✕ and exit 1.
refuse() {
  fail "$@"
  exit 1
}

# What this machine is, for the header and the unsupported-machine line.
machine_word="this machine"

# --- before anything else ------------------------------------------------------

case "${RV_INSTALL_MODE:-}" in
  ''|enforce|observe) ;;
  *)
    refuse "RV_INSTALL_MODE must be enforce (got: $RV_INSTALL_MODE)"
    ;;
esac

os="$(uname -s)"
arch="$(uname -m)"
ver=""

# --- analytics -----------------------------------------------------------------
# Where installs fail, before rv is on the machine: `install_started` once
# the script runs, `install_failed` with the step it stopped at and its exit
# code. Names and codes only, never a path, host or anything typed. The
# random id goes to rv setup (RV_ANALYTICS_ID), so PostHog joins these to
# the `install` event setup sends; an upgrade keeps the id rv already has.
# Off with DO_NOT_TRACK=1, RV_ANALYTICS=0, CI, "analytics": {"enabled":
# false} in ~/.config/rv/config.json, or no key (open trees: the release
# workflow writes it into the line below, Scripts/bundle-posthog-key.sh).
posthog_key=""
posthog_url="${RV_POSTHOG_HOST:-https://us.i.posthog.com}/batch/"
ana_on=0
ana_id=""
ana_step="start"
ana_sent_fail=0

ana_word() {
  printf '%s' "$1" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9._-' '_' | cut -c1-64
}

ana_init() {
  [ -n "$posthog_key" ] || return 0
  [ -z "${DO_NOT_TRACK:-}" ] || [ "${DO_NOT_TRACK:-}" = "0" ] || return 0
  case "$(ana_word "${RV_ANALYTICS:-}")" in 0|false|off|no) return 0 ;; esac
  [ -z "${CI:-}" ] || [ "${CI:-}" = "0" ] || [ "${CI:-}" = "false" ] || return 0
  command -v curl >/dev/null 2>&1 || return 0
  ana_config="${HOME:-/nonexistent}/.config/rv/config.json"
  if [ -f "$ana_config" ] && tr -d ' \t\r\n' < "$ana_config" 2>/dev/null \
    | grep -q -e '"analytics":{"enabled":false' -e '"analytics.enabled":false'; then
    return 0
  fi
  ana_id_file="${HOME:-/nonexistent}/.config/rv/analytics-id"
  if [ -f "$ana_id_file" ]; then
    ana_id="$(ana_word "$(head -c 64 "$ana_id_file" 2>/dev/null)")"
  fi
  if [ -z "$ana_id" ]; then
    if [ -r /proc/sys/kernel/random/uuid ]; then
      ana_id="$(cat /proc/sys/kernel/random/uuid)"
    elif command -v uuidgen >/dev/null 2>&1; then
      ana_id="$(uuidgen)"
    fi
    ana_id="$(ana_word "$ana_id")"
  fi
  [ -n "$ana_id" ] || return 0
  ana_on=1
  export RV_ANALYTICS_ID="$ana_id"
}

# ana_send EVENT WAIT [KEY VALUE]...: one event; WAIT=1 waits up to 3 s.
ana_send() {
  [ "$ana_on" = 1 ] || return 0
  ana_event="$1"
  ana_wait="$2"
  shift 2
  ana_props="\"distinct_id\":\"$ana_id\",\"os\":\"$(ana_word "$os")\",\"arch\":\"$(ana_word "$arch")\""
  ana_props="$ana_props,\"os_version\":\"$(ana_word "${ver:-$(uname -r)}")\",\"\$process_person_profile\":false,\"\$geoip_disable\":true"
  ana_props="$ana_props,\"rv_version\":\"$(ana_word "${new_version:-unknown}")\",\"install_kind\":\"$(ana_word "${install_kind:-fresh}")\""
  while [ $# -ge 2 ]; do
    ana_props="$ana_props,\"$(ana_word "$1")\":\"$(ana_word "$2")\""
    shift 2
  done
  ana_body="{\"api_key\":\"$posthog_key\",\"batch\":[{\"event\":\"$ana_event\",\"properties\":{$ana_props}}]}"
  if [ "$ana_wait" = 1 ]; then
    curl -fsS -m 3 -o /dev/null -H 'Content-Type: application/json' --data "$ana_body" "$posthog_url" \
      >/dev/null 2>&1 || :
  else
    (curl -fsS -m 5 -o /dev/null -H 'Content-Type: application/json' --data "$ana_body" "$posthog_url" \
      >/dev/null 2>&1 || :) &
  fi
}

# Called on every exit with its status: a failed run says where it stopped.
ana_exit() {
  [ "$1" != 0 ] || return 0
  [ "$ana_sent_fail" = 0 ] || return 0
  ana_sent_fail=1
  if [ "$1" = 130 ] || [ "$1" = 143 ]; then
    ana_send install_failed 1 step "$ana_step" exit_code "$1" result cancelled
  else
    ana_send install_failed 1 step "$ana_step" exit_code "$1" result failed
  fi
}

ana_init
trap 'ana_exit $?' EXIT
ana_send install_started 0

refuse_machine() {
  ana_step="unsupported_machine"
  case "$os" in
    Darwin)
      if [ "$arch" = "arm64" ]; then chip="Apple Silicon"; else chip="Intel"; fi
      this="macOS${ver:+ $ver} on $chip"
      ;;
    Linux) this="Linux on $arch" ;;
    *) refuse "rv needs macOS 15 on Apple Silicon, or Linux on arm64 or x86_64" ;;
  esac
  refuse "rv needs macOS 15 on Apple Silicon, or Linux on arm64 or x86_64" "this is $this"
}

case "$os" in
  Darwin)
    ver="$(sw_vers -productVersion 2>/dev/null || true)"
    [ "$arch" = "arm64" ] || refuse_machine
    major="${ver%%.*}"
    case "$major" in
      ''|*[!0-9]*) refuse_machine ;;
    esac
    [ "$major" -ge 15 ] || refuse_machine
    machine_word="this Mac"
    platform="macOS $major · Apple Silicon"
    ;;
  Linux)
    case "$arch" in
      aarch64) platform="Linux · arm64" ;;
      x86_64) platform="Linux · x86_64" ;;
      *) refuse_machine ;;
    esac
    ;;
  *)
    refuse_machine
    ;;
esac

: "${HOME:?HOME is required}"

# Linux: rvd binds $XDG_RUNTIME_DIR/rv/evaluate.sock, or
# /run/user/<uid>/rv/evaluate.sock when XDG_RUNTIME_DIR is unset. With no
# login manager (containers, WSL without systemd, su/sudo -u logins) nothing
# makes /run/user/<uid>, and only root can under a root-owned /run/user, so
# rv setup could never start rvd. Say so before anything is downloaded.
# Narrow on purpose: XDG_RUNTIME_DIR unset, not root, nothing at that path,
# and /run/user not writable by this user.
if [ "$os" = "Linux" ] && [ -z "${XDG_RUNTIME_DIR+set}" ]; then
  runtime_uid="$(id -u)"
  runtime_dir="/run/user/$runtime_uid"
  if [ "$runtime_uid" != "0" ] && [ ! -e "$runtime_dir" ] && [ ! -L "$runtime_dir" ] && [ ! -w /run/user ]; then
    refuse "rv can't start rvd here: XDG_RUNTIME_DIR is unset and $runtime_dir does not exist" \
      "no login manager (logind) created it, and only root can" \
      "rvd keeps its socket there, so rv setup could not start it; nothing was downloaded or installed" \
      "fix: as root, install -d -m 0755 /run/user && install -d -m 0700 -o $runtime_uid $runtime_dir; or set XDG_RUNTIME_DIR to a directory only you can access, for rvd and for your agents" \
      "/run is usually a tmpfs, so $runtime_dir must be made again after a reboot or container restart"
  fi
fi

bin="$HOME/.local/bin"
mkdir -p "$bin"

release_repo="https://github.com/christopherkarani/rv/releases"
# Set by resolve_release_tag: $release_repo/download/<tag>.
release_base=""
release_tag=""
sums_file=""
# Laya judge weights (Hugging Face). macOS curl installs fetch these into
# ~/.config/rv/models/laya-ft-v2-coreml so the judge binds on first run;
# Linux skips (no ONNX runtime yet — an ONNX-only dir would read as
# packs-only). Pinned by Scripts/laya/hf-upload.py; the same pins live in
# Scripts/laya/distribution-manifest.json (InstallScriptTests check they
# match). Override only via the env vars below, and update the manifest in
# the same commit.
models_hf_repo="${MODELS_HF_REPO:-karc14/rv-laya-ft-v2-coreml}"
models_hf_rev="${MODELS_HF_REVISION:-a71b1ce7cba9e795334ec60017a23c6488171ce8}"
models_bundle="laya-ft-v2-coreml"
# path, sha256, bytes — must match the manifest's ft engine files.
models_files="model.mlpackage/Manifest.json 3c713c254fee9e6914355e82f4c3e9adc4dbca667a956b284d38f5a18393a1d5 617
model.mlpackage/Data/com.apple.CoreML/model.mlmodel fd60b8928154754362d660163a4a15e203337ae4cb2ccf98b461233db366bce4 356877
model.mlpackage/Data/com.apple.CoreML/weights/weight.bin 5abb590e28cef8c312b3afc2f28046f186f1127893989bda6a880f352261377b 613899008
tokenizer.json 609d8f4c067cd3950f88594c5a802616cea245823836ef5848ee4fc40aab5b6f 34363188
config.json c0099d659944d44cb3d711b55c25482819f2e8f5e17f2d0b37d6d7cb1b22aba5 423"
# Release assets carry a per-target suffix (rv-linux-x86_64 and friends);
# downloaded files are always staged under their plain names.
case "$os/$arch" in
  Darwin/arm64) target="darwin-arm64" ;;
  Linux/aarch64) target="linux-aarch64" ;;
  Linux/x86_64) target="linux-x86_64" ;;
  *) refuse_machine ;;
esac
# Releases are Developer ID signed by this team (first: v0.2.2): an unsigned
# download is refused unless RV_INSTALL_ALLOW_UNSIGNED=1, and a file signed
# by any other team is always refused.
signed_releases=1
release_team_id="5V273URY46"
# Release key for SHA256SUMS: one `rv-release <key-type> <base64-key>` line
# per key (ssh allowed_signers format, no quotes), the public half of the
# RV_RELEASE_SSH_SIGNING_KEY secret release.yml signs with. If it were
# empty nothing would be verified and Linux installs would warn (macOS still
# has codesign). Pinned, every download needs a SHA256SUMS.sig that
# `ssh-keygen -Y verify` accepts (namespace rv-release) before any asset is
# trusted: a bad signature always refuses, a missing one refuses unless
# RV_INSTALL_ALLOW_UNSIGNED=1. Like the team pin, only this script sets it.
release_ssh_allowed_signers="rv-release ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEMFYUW10a2NhO/jbObXtkUBeEVIEtZr41KYMiXExr8D"
release_sig_principal="rv-release"
release_sig_namespace="rv-release"
tmp_fetch=""
tmp_rv=""
tmp_cli=""
tmp_rvd=""
tmp_host=""
tmp_span=""
tmp_isolation=""
tmp_custodian=""
tmp_local=""
tmp_claim=""
tmp_judge=""
tmp_helper=""
tmp_app=""
tmp_models=""
# The curl running in the background, or nothing.
cpid=""
# Set while an upgrade is between its first and its last file.
swapping=""

# Download progress: bytes so far and expected, shown after the spinner.
progress_total=0
progress_have=0
progress_base=0

cleanup() {
  [ -n "${tmp_rv:-}" ] && rm -f "$tmp_rv"
  [ -n "${tmp_cli:-}" ] && rm -f "$tmp_cli"
  [ -n "${tmp_rvd:-}" ] && rm -f "$tmp_rvd"
  [ -n "${tmp_host:-}" ] && rm -f "$tmp_host"
  [ -n "${tmp_span:-}" ] && rm -f "$tmp_span"
  [ -n "${tmp_isolation:-}" ] && rm -f "$tmp_isolation"
  [ -n "${tmp_custodian:-}" ] && rm -f "$tmp_custodian"
  [ -n "${tmp_local:-}" ] && rm -f "$tmp_local"
  [ -n "${tmp_claim:-}" ] && rm -f "$tmp_claim"
  [ -n "${tmp_judge:-}" ] && rm -f "$tmp_judge"
  [ -n "${tmp_helper:-}" ] && rm -f "$tmp_helper"
  [ -n "${tmp_app:-}" ] && rm -rf "$tmp_app"
  [ -n "${tmp_models:-}" ] && rm -rf "$tmp_models"
  [ -n "${tmp_fetch:-}" ] && rm -rf "$tmp_fetch"
  :
}

# Stops process $1, then everything it started. Background jobs of a script
# ignore Ctrl-C, so an installer that ends has to stop its own.
stop_tree() {
  tree_children="$(ps -A -o pid= -o ppid= 2>/dev/null | awk -v p="$1" '$2 == p { print $1 }')" || tree_children=""
  kill "$1" 2>/dev/null || :
  for tree_child in $tree_children; do
    stop_tree "$tree_child"
  done
}

on_exit() {
  ana_status=$?
  spin_stop || :
  [ -z "$cpid" ] || stop_tree "$cpid" || :
  if [ -n "${box_pid:-}" ]; then
    stop_tree "$box_pid" || :
    for box_part in $box_parts; do
      rm -f "$bin/.$box_part.installing" || :
    done
  fi
  [ -z "${box_state:-}" ] || rm -rf "$box_state" || :
  [ -z "$spin_note" ] || rm -f "$spin_note" || :
  cleanup || :
  # An upgrade that stopped halfway (a full disk, Ctrl-C) must not leave the
  # new hook talking to the old rvd.
  if [ -n "$swapping" ]; then
    swapping=""
    if restore_previous; then
      fail "The upgrade stopped halfway. rv $old_version is back in place."
    else
      fail "The upgrade stopped halfway and rv $old_version couldn't be put back"
      hint "" "run the install line again"
    fi
  fi
  ana_exit "$ana_status" || :
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

bytes_of() {
  if [ -f "$1" ]; then
    wc -c < "$1" | tr -d ' \n'
  else
    printf '0'
  fi
}

content_length() {
  # Last Content-Length after redirects. Empty when unknown / missing.
  # curl -f still prints a 404's headers (GitHub's carry Content-Length: 9)
  # before it exits 22, so a failed probe must print nothing.
  headers="$(curl -fsSIL "$1" 2>/dev/null)" || return 0
  printf '%s\n' "$headers" \
    | tr -d '\r' \
    | awk 'tolower($1) == "content-length:" { print $2 }' \
    | tail -n 1
}

normalize_size() {
  case "$1" in
    ''|*[!0-9]*) printf '0' ;;
    *) printf '%s' "$1" ;;
  esac
}

# `21 of 38 MB` after the download spinner, from real bytes.
progress_update() {
  [ -n "$spin_pid" ] || return 0
  if [ "$bold" = 1 ] && [ "$progress_total" -gt 0 ]; then
    spin_say "$(progress_bar "$progress_have" "$progress_total")"
  elif [ "$progress_total" -gt 0 ]; then
    spin_say "$(megabytes "$progress_have") of $(megabytes "$progress_total") MB"
  elif [ "$progress_have" -gt 0 ]; then
    spin_say "$(megabytes "$progress_have") MB"
  fi
}

# `▇▇▇▇░░░░░░░░  4 of 9 MB`: twelve cells, the filled ones blue.
progress_bar() {
  bar_filled=$(($1 * 12 / $2))
  [ "$bar_filled" -le 12 ] || bar_filled=12
  bar_on=""
  bar_off=""
  bar_cell=0
  while [ "$bar_cell" -lt 12 ]; do
    if [ "$bar_cell" -lt "$bar_filled" ]; then bar_on="${bar_on}▇"; else bar_off="${bar_off}░"; fi
    bar_cell=$((bar_cell + 1))
  done
  printf '%s%s%s%s%s  %s of %s MB%s' "$o_blue" "$bar_on" "$o_grey" "$bar_off" "" "$(megabytes "$1")" "$(megabytes "$2")" "$o_reset"
}

# ✕ for a download that stopped: nothing on this machine changed yet.
refuse_download() {
  cpid=""
  if [ "$progress_total" -gt 0 ]; then
    stopped="Download stopped at $(megabytes "$progress_have") of $(megabytes "$progress_total") MB"
  else
    stopped="Download stopped"
  fi
  fail "$stopped $e_grey(network)$e_reset" "$1" "Nothing on $machine_word changed."
  [ "$tty_out" = 0 ] || printf '\n' >&2
  hint "Run the same command again." ""
  exit 1
}

# What a refused release says first. The detail under it is the exact
# reason, so a report names the file and the check.
release_label() {
  printf 'rv%s' "${new_version:+ $new_version}"
}

# A signature or checksum that does not match: refused, and worth a report.
refuse_unsigned() {
  fail "$(release_label) isn't signed by Rykan. Nothing was installed." "$@"
  [ "$tty_out" = 0 ] || printf '\n' >&2
  hint "Please tell us:" "rykanv.com/security"
  exit 1
}

refuse_checksum() {
  fail "$(release_label) doesn't match its release checksums. Nothing was installed." "$@"
  [ "$tty_out" = 0 ] || printf '\n' >&2
  hint "Please tell us:" "rykanv.com/security"
  exit 1
}

# This machine cannot check the release (a tool is missing, a file is
# missing or unsigned without RV_INSTALL_ALLOW_UNSIGNED=1).
refuse_unchecked() {
  refuse "$(release_label) can't be checked. Nothing was installed." "$@"
}

# 0 when SHA256SUMS lists release file $1.
release_lists() {
  [ -n "$sums_file" ] || return 1
  awk -v n="$1" '$2 == n || $2 == "*" n { found = 1 } END { exit !found }' "$sums_file"
}

# 0 when this release has the optional file $1, whose size probe said $2. A
# probe can fail on its own, so size 0 means "not in this release" only when
# SHA256SUMS doesn't list the file either.
release_has() {
  [ "$2" -gt 0 ] || release_lists "$1"
}

# Download one release asset. Updates the progress from real bytes while
# curl runs. $4 is the local filename when the asset name carries a target
# suffix.
verified_assets=""
download_release_asset() {
  dest="$1"
  name="$2"
  expected="$3"
  local_name="${4:-$name}"
  url="$release_base/$name"
  out="$dest/$local_name"

  curl -fsSL "$url" -o "$out" &
  cpid=$!
  while kill -0 "$cpid" 2>/dev/null; do
    got="$(bytes_of "$out")"
    if [ "$expected" -gt 0 ]; then
      if [ "$got" -gt "$expected" ]; then
        got=$expected
      fi
      progress_have=$((progress_base + got))
    else
      progress_have=$((progress_base + got))
      if [ "$progress_have" -gt "$progress_total" ]; then
        progress_total=$progress_have
      fi
    fi
    progress_update
    sleep 0.05
  done
  if ! wait "$cpid"; then
    refuse_download "failed to download $name from $url"
  fi
  cpid=""
  verify_checksum "$name" "$out"
  verified_assets="$verified_assets$name $local_name
"
  got="$(bytes_of "$out")"
  if [ "$expected" -gt 0 ]; then
    progress_base=$((progress_base + expected))
  else
    progress_base=$((progress_base + got))
  fi
  progress_have=$progress_base
  if [ "$progress_have" -gt "$progress_total" ]; then
    progress_total=$progress_have
  fi
  progress_update
}

# Resolve the release tag exactly once so a download racing a new release
# cannot mix assets from two versions.
resolve_release_tag() {
  tag="${RV_INSTALL_VERSION:-}"
  if [ -z "$tag" ]; then
    final="$(curl -fsSIL -o /dev/null -w '%{url_effective}' "$release_repo/latest" 2>/dev/null)" || final=""
    tag="${final##*/releases/tag/}"
    [ "$tag" != "$final" ] || tag=""
  fi
  case "$tag" in
    ''|*[!A-Za-z0-9._-]*)
      refuse "Couldn't find the rv release to install" \
        "failed to download: could not resolve a release tag (set RV_INSTALL_VERSION to pin one)"
      ;;
  esac
  release_tag="$tag"
  release_base="$release_repo/download/$tag"
}

# Hash via stdin: with a path argument, sha256sum / shasum prefix the digest
# with `\` when the path holds a newline or backslash (e.g. an odd TMPDIR).
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum < "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 < "$1" | awk '{print $1}'
  else
    return 1
  fi
}

# Download SHA256SUMS from the resolved tag. Fails closed: no checksum tool,
# or no SHA256SUMS, means no install.
fetch_checksums() {
  if [ "${RV_INSTALL_SKIP_CHECKSUMS:-}" = "1" ]; then
    warn "RV_INSTALL_SKIP_CHECKSUMS=1 set; downloaded files are NOT verified against SHA256SUMS"
    return 0
  fi
  sha256_of /dev/null >/dev/null 2>&1 || {
    refuse_unchecked "neither sha256sum nor shasum is available to verify the download"
  }
  sums_file="$tmp_fetch/SHA256SUMS"
  if ! curl -fsSL "$release_base/SHA256SUMS" -o "$sums_file"; then
    refuse_download "refusing to install: failed to download $release_base/SHA256SUMS"
  fi
}

# Check SHA256SUMS against the pinned release key (see
# release_ssh_allowed_signers). Absolute ssh-keygen paths: one earlier on
# PATH must not decide this check.
verify_checksums_signature() {
  [ -n "$sums_file" ] || return 0
  if [ -z "$release_ssh_allowed_signers" ]; then
    if [ "$os" = "Linux" ]; then
      warn "release signatures are not verified on Linux yet; downloads are checked only against this release's SHA256SUMS"
    fi
    return 0
  fi
  sig_file="$tmp_fetch/SHA256SUMS.sig"
  if ! curl -fsSL "$release_base/SHA256SUMS.sig" -o "$sig_file"; then
    rm -f "$sig_file"
    if [ "${RV_INSTALL_ALLOW_UNSIGNED:-}" = "1" ]; then
      warn "this release has no SHA256SUMS.sig; RV_INSTALL_ALLOW_UNSIGNED=1 set, so its checksums are NOT verified against rv's release key"
      return 0
    fi
    refuse_unchecked "failed to download $release_base/SHA256SUMS.sig, so SHA256SUMS cannot be checked against rv's release key" \
      "set RV_INSTALL_ALLOW_UNSIGNED=1 to install it anyway"
  fi
  keygen=""
  for candidate in /usr/bin/ssh-keygen /bin/ssh-keygen; do
    if [ -x "$candidate" ]; then
      keygen="$candidate"
      break
    fi
  done
  if [ -z "$keygen" ]; then
    refuse_unchecked "ssh-keygen is not installed, so the release signature cannot be checked (install openssh-client)"
  fi
  signers_file="$tmp_fetch/allowed_signers"
  printf '%s\n' "$release_ssh_allowed_signers" > "$signers_file"
  if ! "$keygen" -Y verify -f "$signers_file" -I "$release_sig_principal" -n "$release_sig_namespace" \
    -s "$sig_file" < "$sums_file" >/dev/null 2>&1; then
    refuse_unsigned "SHA256SUMS.sig is not a valid signature by rv's release key"
  fi
}

# Check one downloaded asset ($1 release name, $2 local path) against
# SHA256SUMS. A missing entry is as fatal as a mismatch.
verify_checksum() {
  [ -n "$sums_file" ] || return 0
  want="$(awk -v n="$1" '$2 == n || $2 == "*" n { print tolower($1); exit }' "$sums_file")"
  if [ -z "$want" ]; then
    refuse_checksum "SHA256SUMS has no entry for $1"
  fi
  have="$(sha256_of "$2")" || have=""
  if [ "$have" != "$want" ]; then
    refuse_checksum "checksum mismatch for $1 (expected $want, got $have)"
  fi
}

fetch_pack_bundles() {
  dest="$1"
  expected="$2"
  # GitHub release assets are files. A bare *_RVPacks.bundle file is not a
  # payload: staging only copies a directory. Optional tarball unpacks to
  # $dest/rv_RVPacks.bundle so the existing [ -d ] stage works. A release
  # without one is fine; a download that breaks off is not.
  name="rv_RVPacks-$target.tar.gz"
  tarball="$dest/$name"

  if release_has "$name" "$expected"; then
    download_release_asset "$dest" "$name" "$expected"
  else
    if ! curl -fsSL "$release_base/$name" -o "$tarball" 2>/dev/null; then
      rm -f "$tarball"
      return 0
    fi
    verify_checksum "$name" "$tarball"
  fi

  # Unpack into a scratch dir, never straight over $dest: the tarball is
  # not signature-checked, and an entry named like a binary must not
  # overwrite the verified downloads beside it. Only pack bundle
  # directories are promoted into $dest.
  unpack="$dest/.packs-unpack"
  rm -rf "$unpack"
  mkdir -p "$unpack"
  if tar -xzf "$tarball" -C "$unpack"; then
    rm -f "$tarball"
    for bundle in "$unpack"/*_RVPacks.bundle "$unpack"/*_RVPacks.resources; do
      [ -d "$bundle" ] && [ ! -L "$bundle" ] || continue
      promoted="$(basename "$bundle")"
      rm -rf "${dest:?}/$promoted"
      mv "$bundle" "$dest/$promoted"
    done
    rm -rf "$unpack"
    return 0
  fi
  rm -rf "$unpack"
  rm -f "$tarball"
  refuse_unchecked "failed to unpack $name"
}

# Linux Swift runtime libraries. The release binaries link the toolchain
# dynamically, and curl-install machines have no toolchain, so the release
# ships the loader closure as a tarball. Required: without these libraries
# nothing runs. Only top-level regular .so files stage; symlinks and other
# names stay in the scratch dir.
fetch_swift_libs() {
  dest="$1"
  expected="$2"
  name="rv-swiftlibs-$target.tar.gz"
  url="$release_base/$name"
  tarball="$dest/$name"

  if [ "$expected" -gt 0 ]; then
    curl -fsSL "$url" -o "$tarball" &
    cpid=$!
    while kill -0 "$cpid" 2>/dev/null; do
      got="$(bytes_of "$tarball")"
      if [ "$got" -gt "$expected" ]; then
        got=$expected
      fi
      progress_have=$((progress_base + got))
      progress_update
      sleep 0.05
    done
    if ! wait "$cpid"; then
      refuse_download "failed to download $name from $url"
    fi
    cpid=""
  else
    if ! curl -fsSL "$url" -o "$tarball" 2>/dev/null; then
      refuse_download "failed to download $name from $url"
    fi
  fi

  verify_checksum "$name" "$tarball"

  unpack="$dest/.swiftlibs-unpack"
  rm -rf "$unpack"
  mkdir -p "$unpack"
  if tar -xzf "$tarball" -C "$unpack"; then
    rm -f "$tarball"
    promoted=0
    for lib in "$unpack"/*.so; do
      [ -f "$lib" ] && [ ! -L "$lib" ] || continue
      cp "$lib" "$dest/$(basename "$lib")"
      promoted=$((promoted + 1))
    done
    rm -rf "$unpack"
    if [ "$promoted" -eq 0 ]; then
      refuse_unchecked "$name contained no shared libraries"
    fi
    if [ "$expected" -gt 0 ]; then
      progress_base=$((progress_base + expected))
      progress_have=$progress_base
      progress_update
    fi
    return 0
  fi
  rm -rf "$unpack"
  rm -f "$tarball"
  refuse_unchecked "failed to unpack $name"
}

# Judge weights (614 MB) are opt-in: the judge is off until `rv auto`
# turns it on, and `rv auto` fetches them itself. RV_INSTALL_MODELS=1 asks
# for them here, on macOS curl installs only: not for local stages
# (RV_INSTALL_BIN: tests/offline), not with RV_INSTALL_NO_MODELS=1, and not
# when a bundle is already installed.
models_dest="$HOME/.config/rv/models/$models_bundle"
models_wanted() {
  [ "$os" = "Darwin" ] || return 1
  [ -z "${RV_INSTALL_BIN:-}" ] || return 1
  [ "${RV_INSTALL_MODELS:-}" = "1" ] || return 1
  [ "${RV_INSTALL_NO_MODELS:-}" != "1" ] || return 1
  # A partial bundle does not count as installed: rv selects any bundle dir
  # that is there and sends judged calls to review until it loads, so
  # re-running the installer must repair a partial bundle (model or
  # tokenizer missing) instead of skipping it.
  if [ -d "$models_dest/model.mlpackage" ] && { [ -f "$models_dest/tokenizer.json" ] || [ -f "$models_dest/tokenizer/tokenizer.json" ]; }; then
    return 1
  fi
  return 0
}

models_bytes() {
  printf '%s\n' "$models_files" | awk '{ total += $3 } END { printf "%d", total }'
}

# Best-effort judge weights for macOS curl installs. Never fails the
# install: any error warns and the guard runs packs-only.
fetch_model_bundle() {
  models_wanted || return 0
  dest="$models_dest"
  command -v shasum >/dev/null 2>&1 || { warn "shasum missing; skipping judge weights"; return 0; }
  tmp_models="$(mktemp -d "${TMPDIR:-/tmp}/rv-models.XXXXXX")" || return 0
  while read -r rel _bytes; do
    [ -n "$rel" ] || continue
    out="$tmp_models/$rel"
    mkdir -p "$(dirname "$out")"
    url="https://huggingface.co/$models_hf_repo/resolve/$models_hf_rev/$rel"
    curl -fsSL --connect-timeout 15 --speed-limit 1000 --speed-time 60 "$url" -o "$out" &
    cpid=$!
    while kill -0 "$cpid" 2>/dev/null; do
      got="$(bytes_of "$out")"
      progress_have=$((progress_base + got))
      if [ "$progress_have" -gt "$progress_total" ]; then
        progress_total=$progress_have
      fi
      progress_update
      sleep 0.05
    done
    if ! wait "$cpid"; then
      cpid=""
      warn "failed to download judge weights ($rel); continuing packs-only"
      rm -rf "$tmp_models"
      tmp_models=""
      return 0
    fi
    cpid=""
    progress_base=$((progress_base + $(bytes_of "$out")))
    progress_have=$progress_base
    progress_update
  done <<EOF
$(printf '%s\n' "$models_files" | awk '{print $1, $3}')
EOF
  total=0
  while read -r rel want_hash want_bytes; do
    [ -n "$rel" ] || continue
    got_hash="$(shasum -a 256 "$tmp_models/$rel" | awk '{print $1}')"
    got_bytes="$(bytes_of "$tmp_models/$rel")"
    if [ "$got_hash" != "$want_hash" ] || [ "$got_bytes" != "$want_bytes" ]; then
      warn "judge weights failed verification ($rel); continuing packs-only"
      rm -rf "$tmp_models"
      tmp_models=""
      return 0
    fi
    total=$((total + got_bytes))
  done <<EOF
$models_files
EOF
  mkdir -p "$HOME/.config/rv/models" || { warn "could not create models dir; continuing packs-only"; rm -rf "$tmp_models"; tmp_models=""; return 0; }
  rm -rf "$dest"
  if ! mv "$tmp_models" "$dest"; then
    warn "could not install judge weights; continuing packs-only"
    rm -rf "$tmp_models" "$dest"
    tmp_models=""
    return 0
  fi
  tmp_models=""
  detail_later "with the judge's weights, $(megabytes "$total") MB ($models_hf_repo @ $(printf '%s' "$models_hf_rev" | cut -c1-12))"
}

# The same version again with RV_INSTALL_MODELS=1: only the weights are new.
repair_model_bundle() {
  models_wanted || return 0
  step_begin "Getting the judge's weights"
  progress_base=0
  progress_have=0
  progress_total="$(models_bytes)"
  fetch_model_bundle
  if models_wanted; then
    step_watch "Couldn't get the judge's weights"
  else
    step_done "Got the judge's weights"
  fi
}

# The last physical line whose text starts with $2. A newline inside
# Identifier=, Executable=, or a path is its own line, so an earlier
# injected TeamIdentifier= is not the signature's team.
last_field_prefix() {
  details=$1
  prefix=$2
  found=
  rest=$details
  while [ -n "$rest" ]; do
    case "$rest" in
      *"
"*)
        line=${rest%%
*}
        rest=${rest#*
}
        ;;
      *)
        line=$rest
        rest=
        ;;
    esac
    case "$line" in
      "$prefix"*) found=$line ;;
    esac
  done
  printf '%s' "$found"
}

# A real spctl verdict is the assessed path, the exact path passed to spctl,
# followed by ": accepted" or ": rejected". A certificate continuation that
# contains "/" and ends in ": accepted" is not a verdict, and neither is a
# bare ": accepted" or ": rejected (the code is valid...)". The source is the
# first source= line after the last real verdict. A later source= does not
# replace it, and a source= before that verdict is dropped.
source_after_verdict() {
  details=$1
  path=$2
  found=
  armed=
  took=
  rest=$details
  while [ -n "$rest" ]; do
    case "$rest" in
      *"
"*)
        line=${rest%%
*}
        rest=${rest#*
}
        ;;
      *)
        line=$rest
        rest=
        ;;
    esac
    if [ "$line" = "$path: accepted" ]; then
      armed=1
      found=
      took=
    else
      case "$line" in
        source=*)
          if [ -n "$armed" ] && [ -z "$took" ]; then
            found=$line
            took=1
          fi
          ;;
      esac
    fi
  done
  printf '%s' "$found"
}

# Prints "real" when a Developer ID Application authority is a certificate
# line, and "injected" when that line is still inside Identifier= or continues
# an earlier authority value. A newline inside the identifier must not become
# a trusted Authority line. Only the last Format= line ends the identifier.
# That includes Format=generic and Format=disk image, not only Mach-O and
# bundle formats. A planted Format=Mach-O before the real Format line does
# not end the span. Bare Format= ends it only when it is the last Format=
# line. CodeDirectory, Signature size=, TeamIdentifier=, and Timestamp= do
# not. A later Authority= line continues the previous authority value; it is
# not a new certificate.
classify_authorities() {
  details=$1
  needle="Authority=Developer ID Application:"
  format_count=0
  rest=$details
  while [ -n "$rest" ]; do
    case "$rest" in
      *"
"*)
        line=${rest%%
*}
        rest=${rest#*
}
        ;;
      *)
        line=$rest
        rest=
        ;;
    esac
    case "$line" in
      Format=*)
        format_count=$((format_count + 1))
        ;;
    esac
  done
  in_identifier=
  seen_authority=
  real=
  injected=
  rest=$details
  while [ -n "$rest" ]; do
    case "$rest" in
      *"
"*)
        line=${rest%%
*}
        rest=${rest#*
}
        ;;
      *)
        line=$rest
        rest=
        ;;
    esac
    case "$line" in
      Identifier=*)
        in_identifier=1
        ;;
      Format=*)
        format_count=$((format_count - 1))
        if [ "$format_count" -eq 0 ]; then
          in_identifier=
        fi
        ;;
      Authority=*)
        case "$line" in
          "$needle"*)
            if [ -n "$in_identifier" ] || [ -n "$seen_authority" ]; then
              injected=1
            else
              real=1
            fi
            ;;
        esac
        seen_authority=1
        ;;
    esac
  done
  printf '%s%s' "${real:+real}" "${injected:+ injected}"
}

# 0 when the Authority phrase appears on a line that does not start with it.
# That line is the leaf name (Identifier= or Executable=), not the certificate.
phrase_outside_authority() {
  details=$1
  needle="Authority=Developer ID Application:"
  rest=$details
  while [ -n "$rest" ]; do
    case "$rest" in
      *"
"*)
        line=${rest%%
*}
        rest=${rest#*
}
        ;;
      *)
        line=$rest
        rest=
        ;;
    esac
    case "$line" in
      "$needle"*) ;;
      *"$needle"*) return 0 ;;
    esac
  done
  return 1
}

# A downloaded macOS release file counts as signed only with a valid,
# notarized Developer ID signature from the pinned team. A broken signature
# or a pinned team that does not match always refuses, including
# libswiftCompatibilitySpan.dylib. Ad-hoc signatures, missing signatures,
# and Developer ID signatures while no team is pinned all take the unsigned
# path: warn until signed_releases=1, then refuse unless
# RV_INSTALL_ALLOW_UNSIGNED=1. A mix of signed and unsigned never installs.
verify_release_signatures() {
  dir="$1"
  shift
  # The pin comes only from this script. An environment override would let
  # whatever ran `curl | sh` (direnv, CI, a wrapper) silently re-pin trust.
  team="$release_team_id"
  # Absolute paths. A codesign earlier on PATH must not decide this check.
  codesign=/usr/bin/codesign
  spctl=/usr/sbin/spctl
  if [ ! -x "$codesign" ]; then
    refuse_unchecked "codesign is not available, so a Developer ID signature cannot be checked"
  fi
  signed=""
  unsigned=""
  for name in "$@"; do
    file="$dir/$name"
    [ -f "$file" ] || [ -d "$file" ] || continue
    # A newline in the path is a new line in codesign and spctl output.
    # Refuse before trusting any field, and name only the basename.
    case "$file" in
      *"
"*)
        refuse_unchecked "$name is not a single path, so its signature cannot be checked"
        ;;
    esac
    details="$("$codesign" -dvv "$file" 2>&1 || true)"
    # "not signed at all" inside Identifier, TMPDIR, or Executable= is not an
    # unsigned file. Only the unsigned diagnostic, and only when no Developer
    # ID authority is present, may take the unsigned warning.
    case "$details" in
      *"Authority=Developer ID Application:"*) ;;
      *"code object is not signed at all"*)
        unsigned="$unsigned $name"
        continue
        ;;
    esac
    case "$name" in
      *.app) verify_flags="--verify --deep --strict" ;;
      *) verify_flags="--verify --strict" ;;
    esac
    # shellcheck disable=SC2086 # verify_flags is a fixed two-word flag set
    if ! "$codesign" $verify_flags "$file" >/dev/null 2>&1; then
      refuse_unsigned "$name has an invalid code signature"
    fi
    # No Developer ID authority above, and the signature verifies, so an
    # ad-hoc file is unsigned for trust purposes: ad-hoc is self-asserted,
    # and refusing it while warning on truly-unsigned files would only push
    # an attacker to strip the signature. The signed_releases switch below
    # governs both. An Authority line keeps the strict path even beside
    # ad-hoc markers: that combination is a forged-injection shape, not a
    # plain ad-hoc file.
    case "$details" in
      *"Authority=Developer ID Application:"*) ;;
      *"Signature=adhoc"*|*"TeamIdentifier=not set"*)
        unsigned="$unsigned $name"
        continue
        ;;
    esac
    # A Developer ID certificate is an Authority line outside Identifier=.
    # The same text in the leaf name, or on a line a newline inside
    # Identifier= created, is not that certificate.
    kinds=$(classify_authorities "$details")
    real_authority=0
    injected_authority=0
    case "$kinds" in
      *real*) real_authority=1 ;;
    esac
    case "$kinds" in
      *injected*) injected_authority=1 ;;
    esac
    leaf_phrase=0
    case "$name" in
      *"Authority=Developer ID Application:"*) leaf_phrase=1 ;;
    esac
    if phrase_outside_authority "$details"; then
      leaf_phrase=1
    fi
    if [ "$injected_authority" = 1 ]; then
      leaf_phrase=1
    fi
    if [ "$real_authority" != 1 ] && [ "$leaf_phrase" != 1 ]; then
      refuse_unsigned "$name is not signed with a Developer ID Application certificate"
    fi
    # No pin yet: a Developer ID file the release cannot attribute (today the
    # Swift toolchain dylib, still carrying its own team's signature) is
    # unsigned for trust purposes. It warns until signed_releases=1, which
    # refuses; pinning the team moves attributed files to the signed path.
    # A pinned team that does not match still refuses below.
    if [ -z "$team" ]; then
      unsigned="$unsigned $name"
      continue
    fi
    team_line=$(last_field_prefix "$details" "TeamIdentifier=")
    sig_line=$(last_field_prefix "$details" "Signature=")
    # A Developer ID dylib is not passed to spctl. Ad-hoc is, including a
    # dylib: Signature=adhoc or TeamIdentifier=not set must not skip it.
    # "Signature=" does not match "Signature size=". A leaf name that
    # contains the Authority phrase is not that certificate, so the dylib
    # still goes through spctl.
    need_spctl=1
    case "$name" in
      *.dylib) need_spctl=0 ;;
    esac
    if [ "$sig_line" = "Signature=adhoc" ] || [ "$team_line" = "TeamIdentifier=not set" ]; then
      need_spctl=1
    fi
    if [ "$leaf_phrase" = 1 ]; then
      need_spctl=1
    fi
    if [ "$need_spctl" = 1 ]; then
      # Gatekeeper's exit status is part of the verdict: a rejected binary
      # whose output still names a Notarized source must not install.
      if verdict="$("$spctl" -a -t open --context context:primary-signature -vv "$file" 2>&1)"; then
        :
      else
        refuse_unsigned "Gatekeeper does not accept $name as notarized"
      fi
      source_line=$(source_after_verdict "$verdict" "$file")
      if [ "$source_line" != "source=Notarized Developer ID" ]; then
        refuse_unsigned "Gatekeeper does not accept $name as notarized"
      fi
    fi
    # The team is the signing certificate's, checked by the Security
    # framework against a code requirement: an Apple anchor, the Developer ID
    # intermediate, a Developer ID Application leaf, and the pinned team as
    # the leaf's OU. Parsed -dvv text is never the team.
    # shellcheck disable=SC2086 # verify_flags is a fixed flag set
    if ! "$codesign" $verify_flags -R "=anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team\"" "$file" >/dev/null 2>&1; then
      refuse_unsigned "$name is not signed by team $team"
    fi
    signed="$signed $name"
  done
  if [ -n "$signed" ] && [ -n "$unsigned" ]; then
    refuse_unsigned "some release files are signed and some are not:$unsigned"
  fi
  [ -n "$unsigned" ] || return 0
  if [ "$signed_releases" = "1" ] && [ "${RV_INSTALL_ALLOW_UNSIGNED:-}" != "1" ]; then
    refuse_unchecked "refusing to install unsigned release files:$unsigned" \
      "set RV_INSTALL_ALLOW_UNSIGNED=1 to install them anyway"
  fi
  release_unsigned=1
  warn "release files are not code-signed:$unsigned"
}

# An admin trust manifest makes hooks trust only the rvd it names; any other
# rvd is denied on every agent tool call. An rvd under ~/.local/bin can only
# meet a manifest's production entry (Developer ID, team, hardened runtime;
# development pins need a root-owned path), so a staged rvd lacking those
# can never be trusted: refuse before staging. This is the necessary
# condition only; rv setup then applies the exact rule. The path override
# exists for tests (as HOME does) and can only skip this check, never add
# trust: hooks always read the fixed path.
trust_manifest="${RV_INSTALL_TRUST_MANIFEST:-/Library/Application Support/RV/peer-trust.json}"

# present | absent | unknown:<reason>. Mirrors C trust_source: only a
# missing path (ENOENT) is "no manifest"; anything that hides the answer
# (an unsearchable or non-directory ancestor) is an invalid manifest there.
trust_manifest_state() {
  if [ -e "$1" ] || [ -L "$1" ]; then
    echo present
    return 0
  fi
  dir=$(dirname "$1")
  while :; do
    if [ -d "$dir" ]; then
      if [ -x "$dir" ]; then echo absent; else echo "unknown:$dir is not searchable"; fi
      return 0
    fi
    if [ -e "$dir" ] || [ -L "$dir" ]; then
      echo "unknown:$dir is not a directory"
      return 0
    fi
    [ "$dir" != "/" ] || { echo absent; return 0; }
    dir=$(dirname "$dir")
  done
}

# The manifest's service-entry value for key $2, or nothing.
manifest_service_field() {
  plutil=/usr/bin/plutil
  [ -x "$plutil" ] || return 0
  i=0
  while [ "$i" -lt 32 ]; do
    role="$("$plutil" -extract "$i.role" raw -o - "$1" 2>/dev/null)" || return 0
    if [ "$role" = "service" ]; then
      "$plutil" -extract "$i.$2" raw -o - "$1" 2>/dev/null || true
      return 0
    fi
    i=$((i + 1))
  done
}

# Why rvd $1 can never satisfy a trust manifest, or nothing.
staged_rvd_trust_gap() {
  codesign=/usr/bin/codesign
  if [ ! -x "$codesign" ]; then
    echo "cannot be checked (codesign is not available)"
    return 0
  fi
  details="$("$codesign" -dvv "$1" 2>&1 || true)"
  case "$details" in
    *"code object is not signed at all"*) echo "is not code-signed"; return 0 ;;
  esac
  if ! "$codesign" --verify --strict "$1" >/dev/null 2>&1; then
    echo "has an invalid code signature"
    return 0
  fi
  case "$details" in
    *"Signature=adhoc"*) echo "is ad-hoc signed"; return 0 ;;
    *"TeamIdentifier=not set"*) echo "has no team identifier"; return 0 ;;
  esac
  case "$(last_field_prefix "$details" "CodeDirectory ")" in
    *runtime*) ;;
    *) echo "lacks hardened runtime" ;;
  esac
}

refuse_untrusted_rvd_under_manifest() {
  [ "$os" = "Darwin" ] || return 0
  state="$(trust_manifest_state "$trust_manifest")"
  case "$state" in
    absent) return 0 ;;
    unknown:*)
      refuse "Can't tell whether this Mac has a trust manifest. Nothing was installed." \
        "refusing to install: cannot tell whether trust manifest $trust_manifest exists (${state#unknown:})" \
        "hooks treat that as an invalid manifest and would deny every agent tool call" \
        "fix: make that directory searchable, or remove the manifest directory with sudo"
      ;;
  esac
  gap="$(staged_rvd_trust_gap "$1/rvd")"
  [ -n "$gap" ] || return 0
  want_id="$(manifest_service_field "$trust_manifest" requiredIdentifier)"
  want_team="$(manifest_service_field "$trust_manifest" requiredTeamIdentifier)"
  if [ -n "$want_id" ] && [ -n "$want_team" ]; then
    requires="requires Developer ID $want_id (team $want_team)"
  else
    requires="requires a Developer ID signed rvd"
  fi
  if [ "${RV_INSTALL_ALLOW_UNSIGNED:-}" = "1" ]; then
    warn "trust manifest $trust_manifest $requires; staged rvd $gap" \
      "RV_INSTALL_ALLOW_UNSIGNED=1, staging it anyway; rv setup will refuse to wire hooks to it"
    return 0
  fi
  refuse "This Mac's trust manifest would refuse this rvd. Nothing was installed." \
    "refusing to install: trust manifest $trust_manifest $requires; staged rvd $gap" \
    "hooks fail closed on an rvd the manifest does not trust, so hooks would deny every agent tool call" \
    "fix: sign the build (RV_RELEASE_SIGN=1 Scripts/release.sh), or remove the manifest: sudo rm '$trust_manifest'" \
    "set RV_INSTALL_ALLOW_UNSIGNED=1 to stage it anyway (rv setup will still refuse to wire hooks)"
}

# Linux release binaries are built on Ubuntu 22.04 and link the system glibc,
# libstdc++, libcurl and libsqlite3 (release.yml fails a build whose GLIBC_
# symbol floor is above linux_glibc_min). Checked before anything downloads,
# so an unsupported host gets a reason instead of binaries that cannot start.
# musl (Alpine) is not supported and always refuses. A local stage
# (RV_INSTALL_BIN) was built on this host and is not checked.
# RV_INSTALL_SKIP_LINUX_CHECKS=1 skips the glibc and library probes (loudly),
# for hosts whose loader layout the probes cannot read (e.g. NixOS nix-ld).
linux_glibc_min="2.35"

# 0 when shared library $1 for this architecture is installed. ldconfig's
# cache answers when it can be read; otherwise the usual library dirs.
linux_has_lib() {
  case "$arch" in
    x86_64) ld_tag="x86-64" ;;
    *) ld_tag="AArch64" ;;
  esac
  ldconfig_bin=""
  for candidate in "$(command -v ldconfig 2>/dev/null || true)" /sbin/ldconfig /usr/sbin/ldconfig; do
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then
      ldconfig_bin="$candidate"
      break
    fi
  done
  if [ -n "$ldconfig_bin" ]; then
    cache="$("$ldconfig_bin" -p 2>/dev/null || true)"
    if [ -n "$cache" ]; then
      printf '%s\n' "$cache" | grep -F "$1 (libc6,$ld_tag" >/dev/null 2>&1
      return
    fi
  fi
  for dir in "/lib/$arch-linux-gnu" "/usr/lib/$arch-linux-gnu" /lib64 /usr/lib64 /lib /usr/lib; do
    [ -e "$dir/$1" ] && return 0
  done
  return 1
}

check_linux_runtime() {
  [ "$os" = "Linux" ] || return 0
  libc="$(getconf GNU_LIBC_VERSION 2>/dev/null || true)"
  case "$libc" in
    glibc\ *) ;;
    *)
      if ldd --version 2>&1 | grep -i musl >/dev/null 2>&1; then
        refuse "rv needs glibc $linux_glibc_min or newer; musl is not supported" \
          "refusing to install: this system uses musl libc (Alpine or similar)"
      fi
      if [ "${RV_INSTALL_SKIP_LINUX_CHECKS:-}" = "1" ]; then
        warn "RV_INSTALL_SKIP_LINUX_CHECKS=1 set; not checking for glibc $linux_glibc_min+ or libcurl/libsqlite3"
        return 0
      fi
      refuse "rv needs glibc $linux_glibc_min or newer; musl is not supported" \
        "refusing to install: cannot tell which C library this system uses (getconf GNU_LIBC_VERSION failed)"
      ;;
  esac
  if [ "${RV_INSTALL_SKIP_LINUX_CHECKS:-}" = "1" ]; then
    warn "RV_INSTALL_SKIP_LINUX_CHECKS=1 set; not checking for glibc $linux_glibc_min+ or libcurl/libsqlite3"
    return 0
  fi
  have="${libc#glibc }"
  have_major="${have%%.*}"
  have_minor="${have#*.}"
  have_minor="${have_minor%%.*}"
  want_major="${linux_glibc_min%%.*}"
  want_minor="${linux_glibc_min#*.}"
  case "$have_major:$have_minor" in
    *[!0-9:]*|:*|*:)
      refuse "rv needs glibc $linux_glibc_min or newer" \
        "refusing to install: cannot read the glibc version ($libc)"
      ;;
  esac
  if [ "$have_major" -lt "$want_major" ] \
    || { [ "$have_major" -eq "$want_major" ] && [ "$have_minor" -lt "$want_minor" ]; }; then
    refuse "rv needs glibc $linux_glibc_min or newer" \
      "refusing to install: this system has glibc $have; rv's Linux release binaries need glibc $linux_glibc_min or newer" \
      "supported: Ubuntu 22.04+, Debian 12+, Fedora 36+, RHEL/Rocky/Alma 10+ (or build from source)"
  fi
  missing=""
  linux_has_lib libcurl.so.4 || missing="$missing libcurl.so.4"
  linux_has_lib libsqlite3.so.0 || missing="$missing libsqlite3.so.0"
  if [ -n "$missing" ]; then
    refuse "rv-cli and rvd will not start without:$missing" \
      "install them first:" \
      "  Debian/Ubuntu: sudo apt-get install libcurl4 libsqlite3-0" \
      "  Fedora/RHEL:   sudo dnf install libcurl sqlite-libs" \
      "  openSUSE:      sudo zypper install libcurl4 libsqlite3-0" \
      "  Arch:          sudo pacman -S curl sqlite"
  fi
}

# --- the install ---------------------------------------------------------------

release_unsigned=0
new_version=""
old_version=""
install_kind=fresh

# The x.y.z `$1 --version` prints, or nothing. Bounded: an old rv that
# hangs must not hang the installer (5 s, or 5 whole-second ticks).
version_of() {
  [ -x "$1" ] || return 0
  version_out="$(mktemp "${TMPDIR:-/tmp}/rv-install-version.XXXXXX" 2>/dev/null)" || return 0
  "$1" --version > "$version_out" 2>/dev/null < /dev/null &
  version_pid=$!
  version_ticks=0
  while kill -0 "$version_pid" 2>/dev/null; do
    version_ticks=$((version_ticks + 1))
    if [ "$frac_sleep" = 1 ]; then
      [ "$version_ticks" -le 50 ] || { kill "$version_pid" 2>/dev/null || :; break; }
      sleep 0.1
    else
      [ "$version_ticks" -le 5 ] || { kill "$version_pid" 2>/dev/null || :; break; }
      sleep 1
    fi
  done
  wait "$version_pid" 2>/dev/null || :
  sed -n 's/^[^0-9]*\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*[0-9A-Za-z.+-]*\).*/\1/p' "$version_out" | head -n 1
  rm -f "$version_out"
}

# The width rv's header uses: the terminal's, at most 66.
header_width() {
  header_cols=0
  if [ "$tty_out" = 1 ] && command -v tput >/dev/null 2>&1; then
    header_cols="$(tput cols 2>/dev/null || printf 0)"
  fi
  case "$header_cols" in ''|*[!0-9]*) header_cols=0 ;; esac
  if [ "$header_cols" -le 0 ]; then
    printf '66'
  elif [ "$header_cols" -lt 42 ]; then
    printf '40'
  elif [ "$header_cols" -gt 68 ]; then
    printf '66'
  else
    printf '%s' "$((header_cols - 2))"
  fi
}

# The bold header: `◆ rv install  0.4.0` (an upgrade: `◆ rv upgrade
# 0.3.0 → 0.4.0`) and the machine pushed to the right, the look rv's own
# screens open with (Ink.header). The ◆ is plain bold: nothing is proven
# yet. rv rewrites this line once the guard is, with a green ◆ and its ON
# pill, every column where it was.
print_bold_header() {
  head_word=install
  head_note="$new_version"
  if [ "$install_kind" = "upgrade" ]; then
    head_word=upgrade
    head_note="$old_version → $new_version"
  fi
  if [ -n "$o_bold" ]; then
    head_left="${o_bold}◆$o_reset ${o_bold}rv $head_word$o_reset${head_note:+  $o_grey$head_note$o_reset}"
    # `◆ rv ` is five columns, ◆ counted as one whatever the locale.
    head_seen=$((5 + ${#head_word}))
    # Counted with "→" as one character, whatever the shell's locale.
    head_note_plain="$(printf '%s' "$head_note" | sed 's/→/>/g')"
    [ -z "$head_note" ] || head_seen=$((head_seen + 2 + ${#head_note_plain}))
    # Counted with "·" as one character, whatever the shell's locale.
    head_plain="$(printf '%s' "$platform" | sed 's/·/./g')"
    head_gap=$(($(header_width) - head_seen - ${#head_plain}))
    [ "$head_gap" -ge 2 ] || head_gap=2
    printf '%s%*s%s%s%s\n' "$head_left" "$head_gap" "" "$o_grey" "$platform" "$o_reset"
  else
    printf '◆ rv %s%s · %s\n' "$head_word" "${head_note:+ · $head_note}" "$platform"
  fi
  pause 0.11
  say ""
}

# The one grey line every run starts with.
print_header() {
  if [ "$bold" = 1 ]; then
    print_bold_header
    return 0
  fi
  case "$install_kind" in
    repair) header="rv $new_version is already installed · checking it instead" ;;
    upgrade) header="rv $old_version → $new_version · $platform" ;;
    *) header="rv${new_version:+ $new_version} · $platform" ;;
  esac
  say ""
  say "$o_grey$header$o_reset"
  say ""
}

# What each box part weighs in this release; 0 for one it doesn't ship.
box_part_sizes() {
  size_claim="$(normalize_size "$(content_length "$release_base/rv-pty-claim-$target")")"
  # Micro-VM backend (`rv workspace run --microvm`). Older releases omit it.
  size_microvm="$(normalize_size "$(content_length "$release_base/rv-microvm-$target")")"
  size_relay="$(normalize_size "$(content_length "$release_base/rv-guest-relay-$target")")"
  # macOS guest backend (`rv workspace run --macvm`). Older releases omit it.
  size_macvm="$(normalize_size "$(content_length "$release_base/rv-macvm-$target")")"
  size_macvm_agent="$(normalize_size "$(content_length "$release_base/rv-macvm-agent-$target")")"
}

# Step 1: SHA256SUMS (and its signature), then every asset, each checked
# against SHA256SUMS as it lands and before anything is unpacked.
download_release() {
  if [ "$bold" = 1 ]; then
    step_begin "Getting the guard"
  else
    step_begin "Downloading $(release_label)"
  fi
  fetch_checksums
  verify_checksums_signature

  size_rv="$(normalize_size "$(content_length "$release_base/rv-$target")")"
  size_cli="$(normalize_size "$(content_length "$release_base/rv-cli-$target")")"
  size_rvd="$(normalize_size "$(content_length "$release_base/rvd-$target")")"
  size_host="$(normalize_size "$(content_length "$release_base/rv-workspace-host-$target")")"
  size_packs="$(normalize_size "$(content_length "$release_base/rv_RVPacks-$target.tar.gz")")"
  # The hook-local door: decides a call with rvd's own code when rvd does
  # not answer. Older releases omit it (the hook then only stops).
  size_local="$(normalize_size "$(content_length "$release_base/rv-hook-local-$target")")"
  size_span=0
  size_claim=0
  size_judge=0
  size_microvm=0
  size_relay=0
  size_macvm=0
  size_macvm_agent=0
  size_approvals=0
  if [ "$os" = "Darwin" ]; then
    size_span="$(normalize_size "$(content_length "$release_base/libswiftCompatibilitySpan.dylib")")"
    box_part_sizes
    # Judge worker pool (dev.rv.judge; `rv setup` registers it). Older releases omit it.
    size_judge="$(normalize_size "$(content_length "$release_base/rv-judge-$target")")"
    size_approvals="$(normalize_size "$(content_length "$release_base/rv-approvals-darwin-arm64.zip")")"
  fi

  progress_total=$((size_rv + size_cli + size_rvd + size_host + size_packs + size_local + size_span + size_claim + size_judge + size_microvm + size_relay + size_macvm + size_macvm_agent + size_approvals))
  if [ "$box_later" = 1 ]; then
    # Box parts come after the verdict (box_parts_start), not with the guard.
    progress_total=$((progress_total - size_claim - size_microvm - size_relay - size_macvm - size_macvm_agent))
  fi
  size_isolation=0
  size_swiftlibs=0
  size_custodian=0
  if [ "$os" = "Linux" ]; then
    size_isolation="$(normalize_size "$(content_length "$release_base/rv-isolation-exec-$target")")"
    size_swiftlibs="$(normalize_size "$(content_length "$release_base/rv-swiftlibs-$target.tar.gz")")"
    # Optional: releases before the Linux approvals custodian omit it.
    size_custodian="$(normalize_size "$(content_length "$release_base/rv-mcp-custodian-$target")")"
    progress_total=$((progress_total + size_isolation + size_swiftlibs + size_custodian))
  fi
  if models_wanted; then
    progress_total=$((progress_total + $(models_bytes)))
  fi
  progress_base=0
  progress_have=0
  progress_update

  download_release_asset "$tmp_fetch" "rv-$target" "$size_rv" "rv"
  download_release_asset "$tmp_fetch" "rv-cli-$target" "$size_cli" "rv-cli"
  download_release_asset "$tmp_fetch" "rvd-$target" "$size_rvd" "rvd"
  download_release_asset "$tmp_fetch" "rv-workspace-host-$target" "$size_host" "rv-workspace-host"
  chmod 755 "$tmp_fetch/rv" "$tmp_fetch/rv-cli" "$tmp_fetch/rvd" "$tmp_fetch/rv-workspace-host"
  if release_has "rv-hook-local-$target" "$size_local"; then
    download_release_asset "$tmp_fetch" "rv-hook-local-$target" "$size_local" "rv-hook-local"
    chmod 755 "$tmp_fetch/rv-hook-local"
  fi
  if [ "$os" = "Darwin" ] && release_has "libswiftCompatibilitySpan.dylib" "$size_span"; then
    download_release_asset "$tmp_fetch" "libswiftCompatibilitySpan.dylib" "$size_span"
    chmod 755 "$tmp_fetch/libswiftCompatibilitySpan.dylib"
  fi
  if [ "$os" = "Darwin" ] && [ "$box_later" = 0 ] && release_has "rv-pty-claim-$target" "$size_claim"; then
    download_release_asset "$tmp_fetch" "rv-pty-claim-$target" "$size_claim" "rv-pty-claim"
    chmod 755 "$tmp_fetch/rv-pty-claim"
  fi
  if [ "$os" = "Darwin" ] && release_has "rv-judge-$target" "$size_judge"; then
    download_release_asset "$tmp_fetch" "rv-judge-$target" "$size_judge" "rv-judge"
    chmod 755 "$tmp_fetch/rv-judge"
  fi
  if [ "$os" = "Darwin" ] && [ "$box_later" = 0 ] \
    && release_has "rv-microvm-$target" "$size_microvm" && release_has "rv-guest-relay-$target" "$size_relay"; then
    download_release_asset "$tmp_fetch" "rv-microvm-$target" "$size_microvm" "rv-microvm"
    download_release_asset "$tmp_fetch" "rv-guest-relay-$target" "$size_relay" "rv-guest-relay"
    chmod 755 "$tmp_fetch/rv-microvm" "$tmp_fetch/rv-guest-relay"
  fi
  if [ "$os" = "Darwin" ] && [ "$box_later" = 0 ] \
    && release_has "rv-macvm-$target" "$size_macvm" && release_has "rv-macvm-agent-$target" "$size_macvm_agent"; then
    download_release_asset "$tmp_fetch" "rv-macvm-$target" "$size_macvm" "rv-macvm"
    download_release_asset "$tmp_fetch" "rv-macvm-agent-$target" "$size_macvm_agent" "rv-macvm-agent"
    chmod 755 "$tmp_fetch/rv-macvm" "$tmp_fetch/rv-macvm-agent"
  fi
  # Optional: releases without a provisioned custodian bundle omit the asset.
  if [ "$os" = "Darwin" ] && release_has "rv-approvals-darwin-arm64.zip" "$size_approvals"; then
    download_release_asset "$tmp_fetch" "rv-approvals-darwin-arm64.zip" "$size_approvals"
    ditto -x -k "$tmp_fetch/rv-approvals-darwin-arm64.zip" "$tmp_fetch"
    rm -f "$tmp_fetch/rv-approvals-darwin-arm64.zip"
  fi
  if [ "$os" = "Linux" ]; then
    download_release_asset "$tmp_fetch" "rv-isolation-exec-$target" "$size_isolation" "rv-isolation-exec"
    chmod 755 "$tmp_fetch/rv-isolation-exec"
    if release_has "rv-mcp-custodian-$target" "$size_custodian"; then
      download_release_asset "$tmp_fetch" "rv-mcp-custodian-$target" "$size_custodian" "rv-mcp-custodian"
      chmod 755 "$tmp_fetch/rv-mcp-custodian"
    fi
  fi
  fetch_pack_bundles "$tmp_fetch" "$size_packs"
  if [ "$os" = "Linux" ]; then
    fetch_swift_libs "$tmp_fetch" "$size_swiftlibs"
  fi
  # Judge weights ride the same step. Best-effort: any failure warns and
  # the install continues packs-only.
  fetch_model_bundle
  guard_bytes=$progress_base
  # The bold look keeps one step open through the check and the copy.
  [ "$bold" = 1 ] || step_done "Downloaded $(release_label)" "$(megabytes "$progress_base") MB"
}

# Refusals any stage gets before it is copied in, downloaded or local.
check_stage() {
  if [ "$os" = "Linux" ] && [ ! -x "$src/rv-isolation-exec" ]; then
    refuse "Linux installation requires executable rv-isolation-exec" "nothing was installed"
  fi

  refuse_untrusted_rvd_under_manifest "$src"

  if [ "$os" = "Darwin" ] && command -v otool >/dev/null 2>&1; then
    if otool -L "$src/rv-cli" 2>/dev/null | grep -q 'libswiftCompatibilitySpan.dylib' \
      && [ ! -f "$src/libswiftCompatibilitySpan.dylib" ]; then
      refuse "rv-cli needs libswiftCompatibilitySpan.dylib beside it" "nothing was installed"
    fi
  fi
}

# Step 2: what the download is. Every asset still on disk is checked against
# SHA256SUMS once more right before staging; on macOS every file must also
# carry rv's notarized Developer ID signature (verify_release_signatures).
check_release() {
  [ "$bold" = 1 ] || step_begin "Checking the signature"
  src="$tmp_fetch"
  [ -x "$src/rv" ] && [ -x "$src/rv-cli" ] && [ -x "$src/rvd" ] && [ -x "$src/rv-workspace-host" ] || {
    refuse_unchecked "download did not produce executable rv, rv-cli, rvd, and rv-workspace-host"
  }
  while read -r asset_name asset_local; do
    [ -n "$asset_name" ] || continue
    [ -f "$src/$asset_local" ] || continue
    verify_checksum "$asset_name" "$src/$asset_local"
  done <<EOF
$verified_assets
EOF
  if [ "$os" = "Darwin" ]; then
    verify_release_signatures "$src" libswiftCompatibilitySpan.dylib \
      rv rv-cli rvd rv-workspace-host rv-hook-local rv-pty-claim rv-judge rv-microvm rv-macvm rv-macvm-agent RVApprovals.app
  fi
  check_stage
  if [ "$bold" = 1 ]; then
    if [ "$os" = "Darwin" ]; then
      if [ "$release_unsigned" = 1 ]; then guard_words="not code-signed"; else guard_words="signed by Rykan, notarized"; fi
    elif [ -z "$sums_file" ]; then
      guard_words="checksums skipped"
    else
      guard_words="matched the release checksums"
    fi
    return 0
  fi
  if [ "$os" = "Darwin" ]; then
    if [ "$release_unsigned" = 1 ]; then
      step_watch "$(release_label) isn't code-signed; installing it anyway"
    else
      step_done "Signed by Rykan, notarized by Apple"
    fi
  elif [ -z "$sums_file" ]; then
    step_watch "Skipped the release checksums (RV_INSTALL_SKIP_CHECKSUMS=1)"
  else
    step_done "Matched the release checksums"
  fi
}

# Step 3, macOS upgrades only. An rv-workspace-host (a box helper) from the
# old version outlives the swap, and the next `rv claude` then fails with a
# false "trust pin … needs an administrator". So the helpers that serve no
# box stop before the swap. A host runs each box's agent as its own child
# process (WorkspaceSessionSupervisor), so a host with no child runs nothing.
# Only hosts this user's rv launched are touched: argv is exactly
# "$bin/rv-workspace-host --workspace <dir>" (WorkspaceHostLauncher), the
# host leads its own process group (rv spawns it with setsid), and it is
# this user's. SIGTERM only: the host keeps SIGTERM's default action, so its
# lock drops and the next start recovers the box's volume and saved changes.
# A host with a child, one that does not go, or one ps cannot read stays
# running on the old version, and is named.
stop_idle_box_helpers() {
  helper_prefix="$bin/rv-workspace-host --workspace "
  helper_me="$(id -u)"
  helper_table="$(ps -A -o pid= -o ppid= -o pgid= -o uid= -o args= 2>/dev/null)" || return 0
  # pid, then 1 when it has a child, then the workspace.
  helper_hosts="$(printf '%s\n' "$helper_table" | awk -v prefix="$helper_prefix" -v me="$helper_me" '
    { line = $0; sub(/^[ \t]*[0-9]+[ \t]+[0-9]+[ \t]+-?[0-9]+[ \t]+[0-9]+[ \t]/, "", line)
      pid[NR] = $1; ppid[NR] = $2; pgid[NR] = $3; uid[NR] = $4; args[NR] = line; parent[$2] = 1 }
    END {
      for (i = 1; i <= NR; i++) {
        if (uid[i] == me && index(args[i], prefix) == 1) host[pid[i]] = 1
      }
      for (i = 1; i <= NR; i++) {
        if (!(pid[i] in host)) continue
        # A host'"'"'s own fork carries its argv; it is the host'"'"'s child, not a host.
        if (ppid[i] in host) continue
        busy = (pid[i] in parent) || pgid[i] != pid[i]
        print pid[i] "\t" (busy ? 1 : 0) "\t" substr(args[i], length(prefix) + 1)
      }
    }')"
  [ -n "$helper_hosts" ] || return 0

  step_begin "Stopping idle box helpers"
  helpers_stopped=0
  helpers_left=""
  helper_tab="$(printf '\t')"
  while IFS="$helper_tab" read -r helper_pid helper_busy helper_workspace; do
    [ -n "$helper_pid" ] || continue
    if [ "$helper_busy" = 0 ] && stop_box_helper "$helper_pid"; then
      helpers_stopped=$((helpers_stopped + 1))
    else
      helpers_left="$helpers_left$helper_workspace
"
    fi
  done <<EOF
$helper_hosts
EOF
  helpers_left="$(printf '%s' "$helpers_left" | sort -u)"
  while read -r helper_workspace; do
    [ -n "$helper_workspace" ] || continue
    detail_later "your box in $(tilde "$helper_workspace") keeps $old_version until you exit it"
  done <<EOF
$helpers_left
EOF
  if [ "$helpers_stopped" -gt 0 ]; then
    plural="s"
    [ "$helpers_stopped" != 1 ] || plural=""
    step_done "Stopped $helpers_stopped idle box helper$plural"
  else
    step_watch "Left the box helpers running"
  fi
}

# SIGTERM one idle host, after checking again that the pid still runs the
# host and has no child. 0 once it is gone (3 s at most).
stop_box_helper() {
  helper_now="$(ps -o args= -p "$1" 2>/dev/null)" || return 1
  case "$helper_now" in
    "$helper_prefix"*) ;;
    *) return 1 ;;
  esac
  if ps -A -o ppid= 2>/dev/null | awk -v p="$1" '$1 == p { found = 1 } END { exit found ? 0 : 1 }'; then
    return 1
  fi
  kill -TERM "$1" 2>/dev/null || return 1
  helper_waits=0
  while kill -0 "$1" 2>/dev/null; do
    # Gone but not yet reaped by its parent is gone.
    case "$(ps -o stat= -p "$1" 2>/dev/null)" in
      Z*|'') break ;;
    esac
    helper_waits=$((helper_waits + 1))
    [ "$helper_waits" -le 30 ] || return 1
    if [ "$frac_sleep" = 1 ]; then sleep 0.1; else sleep 1; fi
  done
  return 0
}

# Upgrades keep the files they replace in $bin/.rv-previous (hard links
# where the filesystem allows, else copies; packs and RVApprovals.app as
# copies) until the new `rv setup` succeeds. If the new rvd does not answer,
# restore_previous moves them back. `.added` names files the new version
# adds, which go when the old one comes back. A later install replaces the
# directory, and a successful setup deletes it.
aside="$bin/.rv-previous"
aside_files="rv rv-cli rv-workspace-host rv-hook-local libswiftCompatibilitySpan.dylib rv-isolation-exec rv-mcp-custodian rv-pty-claim rv-judge rv-microvm rv-guest-relay rv-macvm rv-macvm-agent .rv-swiftlibs"

keep_one() {
  if [ -L "$1" ]; then
    cp -PR "$1" "$2"
  elif [ -f "$1" ]; then
    ln "$1" "$2" 2>/dev/null || cp -p "$1" "$2"
  else
    return 2
  fi
}

keep_aside() {
  rm -rf "$aside" || return 1
  mkdir -p "$aside/lib" "$aside/bundles" || return 1
  : > "$aside/.added" || return 1
  for kept in $aside_files rvd; do
    keep_status=0
    keep_one "$bin/$kept" "$aside/$kept" || keep_status=$?
    case "$keep_status" in
      0) ;;
      2) printf '%s\n' "$kept" >> "$aside/.added" || return 1 ;;
      *) return 1 ;;
    esac
  done
  if [ -f "$bin/.rv-swiftlibs" ]; then
    while read -r kept; do
      case "$kept" in lib*.so*) ;; *) continue ;; esac
      case "$kept" in */*) continue ;; esac
      [ -f "$bin/$kept" ] || continue
      keep_one "$bin/$kept" "$aside/lib/$kept" || return 1
    done < "$bin/.rv-swiftlibs"
  fi
  # A library nothing recorded that the new version writes over.
  for lib in "$src"/*.so; do
    kept="$(basename "$lib")"
    [ -f "$lib" ] && [ -f "$bin/$kept" ] && [ ! -e "$aside/lib/$kept" ] || continue
    keep_one "$bin/$kept" "$aside/lib/$kept" || return 1
  done
  for bundle in "$bin"/*_RVPacks.bundle "$bin"/*_RVPacks.resources; do
    [ -d "$bundle" ] && [ ! -L "$bundle" ] || continue
    cp -R "$bundle" "$aside/bundles/" || return 1
  done
  if [ "$os" = "Darwin" ]; then
    if [ -d "$HOME/Applications/RVApprovals.app" ]; then
      cp -R "$HOME/Applications/RVApprovals.app" "$aside/RVApprovals.app" || return 1
    else
      : > "$aside/.no-app" || return 1
    fi
  fi
}

# Once the new version proved itself, the one it replaced goes onto the
# shelf ($bin/.rv-versions/<version>), flat like a local stage, so
# `rv upgrade --undo` can put it back (bold pass B8). The two newest stay.
# Best effort: a shelf that can't be written only loses the way back.
versions="$bin/.rv-versions"
shelve_previous() {
  [ -d "$aside" ] || return 0
  case "$old_version" in ''|.*|*[!0-9A-Za-z.+-]*) return 1 ;; esac
  shelving="$versions/.$old_version.installing"
  mkdir -p "$versions" || return 1
  rm -rf "$shelving" || return 1
  mv "$aside" "$shelving" || return 1
  for kept in "$shelving/lib"/* "$shelving/bundles"/*; do
    [ -e "$kept" ] || continue
    mv "$kept" "$shelving/" || return 1
  done
  rm -rf "${shelving:?}/lib" "${shelving:?}/bundles" "${shelving:?}/.added" "${shelving:?}/.no-app" || return 1
  touch "$shelving" || :
  rm -rf "${versions:?}/$old_version" || return 1
  mv "$shelving" "$versions/$old_version" || return 1
  # The newest two by when they were shelved; ls leaves out dot names.
  ls -1t "$versions" 2>/dev/null | tail -n +3 | while read -r stale; do
    case "$stale" in ''|.*|*/*) continue ;; esac
    rm -rf "${versions:?}/$stale"
  done
  return 0
}

# Whether the kept file $1 still is the file at $2 (its hard link): not
# replaced yet, and GNU mv refuses to move a file onto itself.
same_file() {
  [ "$(ls -di "$1" | awk '{ print $1 }')" = "$(ls -di "$2" 2>/dev/null | awk '{ print $1 }')" ]
}

# Puts the kept files back with the install's own care: renames into place,
# packs and helpers first, rvd last. Called in an `if`, so every step
# checks its own status.
restore_previous() {
  [ -d "$aside" ] || return 1
  # Before .added: that list can name .rv-swiftlibs itself.
  if [ -f "$bin/.rv-swiftlibs" ]; then
    while read -r lib; do
      case "$lib" in lib*.so*) ;; *) continue ;; esac
      case "$lib" in */*) continue ;; esac
      [ -e "$aside/lib/$lib" ] || rm -f "$bin/$lib" || return 1
    done < "$bin/.rv-swiftlibs"
  fi
  while read -r added; do
    case "$added" in ''|rvd|*/*) continue ;; esac
    rm -f "$bin/$added" || return 1
  done < "$aside/.added"
  for lib in "$aside/lib"/*; do
    [ -e "$lib" ] || [ -L "$lib" ] || continue
    kept="$bin/$(basename "$lib")"
    same_file "$lib" "$kept" || mv -f "$lib" "$kept" || return 1
  done
  for kept in $aside_files; do
    [ -e "$aside/$kept" ] || [ -L "$aside/$kept" ] || continue
    same_file "$aside/$kept" "$bin/$kept" || mv -f "$aside/$kept" "$bin/$kept" || return 1
  done
  for bundle in "$aside/bundles"/*; do
    [ -d "$bundle" ] || continue
    bundle_name="$(basename "$bundle")"
    rm -rf "$bin/.$bundle_name.installing" || return 1
    mv "$bundle" "$bin/.$bundle_name.installing" || return 1
    rm -rf "${bin:?}/$bundle_name" || return 1
    mv "$bin/.$bundle_name.installing" "$bin/$bundle_name" || return 1
  done
  if [ -d "$aside/RVApprovals.app" ]; then
    rm -rf "$HOME/Applications/.RVApprovals.app.installing" || return 1
    mv "$aside/RVApprovals.app" "$HOME/Applications/.RVApprovals.app.installing" || return 1
    rm -rf "$HOME/Applications/RVApprovals.app" || return 1
    mv "$HOME/Applications/.RVApprovals.app.installing" "$HOME/Applications/RVApprovals.app" || return 1
  elif [ -f "$aside/.no-app" ]; then
    rm -rf "$HOME/Applications/RVApprovals.app" || return 1
  fi
  # rvd last, as in the install: the running rvd exits once its binary
  # changes, and launchd or systemd start the old one.
  if [ -e "$aside/rvd" ] || [ -L "$aside/rvd" ]; then
    same_file "$aside/rvd" "$bin/rvd" || mv -f "$aside/rvd" "$bin/rvd" || return 1
  fi
  rm -rf "$aside" || :
  return 0
}

# Upgrades on macOS: the new version answers this Mac's last 7 days of
# commands before it guards anything (bold pass B10, B11), run from where
# it was downloaded, so nothing is placed yet. 70: a core stop would get
# through, and nothing switches (rv printed why). Any other failure: the
# rehearsal couldn't run, and the test stop after the swap decides.
# RV_INSTALL_REHEARSE=0 skips it.
rehearse_upgrade() {
  [ "$install_kind" = "upgrade" ] && [ "$os" = "Darwin" ] || return 0
  [ "${RV_INSTALL_REHEARSE:-1}" != "0" ] || return 0
  rehearse_status=0
  # rv says how many rows it painted and how many answers changed, so the
  # bold look can fold them into the verdict: "ROWS CHANGED".
  rehearse_said="$(mktemp "${TMPDIR:-/tmp}/rv-rehearse.XXXXXX" 2>/dev/null)" || rehearse_said=""
  RV_INSTALL_FROM_VERSION="$old_version" RV_INSTALL_LEAD="$lead" RV_INSTALL_ROWS_FILE="$rehearse_said" \
    "$src/rv" upgrade --rehearse || rehearse_status=$?
  rehearse_rows=""
  if [ -n "$rehearse_said" ]; then
    read -r rehearse_rows rehearse_changed < "$rehearse_said" 2>/dev/null || :
    rm -f "$rehearse_said"
  fi
  case "$rehearse_rows" in
    ''|*[!0-9]*) dirty=1 ;;
    *)
      rows_painted=$((rows_painted + rehearse_rows))
      steps_painted=$((steps_painted + 1))
      ;;
  esac
  case "$rehearse_changed" in
    ''|*[!0-9]*) rehearse_changed=0 ;;
  esac
  case "$rehearse_status" in
    0) ;;
    70) exit 70 ;;
    *) step_watch "Couldn't rehearse $new_version; the test stop decides" ;;
  esac
}

# Step 4.
install_step() {
  if [ "$bold" = 1 ] && [ "$install_kind" = "upgrade" ]; then
    # The guard's step ended before the rehearsal; this one is the swap.
    step_begin "Switching"
    keep_aside || {
      rm -rf "$aside" || :
      refuse "Couldn't keep $old_version aside. Nothing was installed." "copying into $(tilde "$aside") failed"
    }
    install_binaries
    step_done "Switched" "kept $old_version to go back to"
    return 0
  fi
  if [ "$bold" = 1 ]; then
    # One step from download to placed (bold pass B13): a local stage
    # starts it here, a download already did.
    [ "$step_open" = 1 ] || step_begin "Getting the guard"
    install_binaries
    step_done "Got the guard" "$(megabytes "$guard_bytes") MB · $guard_words"
    return 0
  fi
  if [ "$install_kind" = "upgrade" ]; then
    step_begin "Swapping in $new_version"
    keep_aside || {
      rm -rf "$aside" || :
      refuse "Couldn't keep $old_version aside. Nothing was installed." "copying into $(tilde "$aside") failed"
    }
    install_binaries
    step_done "Swapped in $new_version, kept $old_version aside"
  else
    step_begin "Installing"
    install_binaries
    step_done "Installed in $(tilde "$bin")"
  fi
}

# Stage, then swap: every file is copied to a `.installing` name beside its
# destination first, then renamed into place. rvd goes last.
install_binaries() {
  # Stage all required copies before touching any destination: a copy failure
  # must leave the previous install intact, never a torn trio (new C rv with
  # no rv-cli sibling makes doctor unreachable and hooks deny-only).
  tmp_rv="$bin/.rv.installing"
  tmp_cli="$bin/.rv-cli.installing"
  tmp_rvd="$bin/.rvd.installing"
  tmp_host="$bin/.rv-workspace-host.installing"
  tmp_claim=""
  tmp_judge=""
  tmp_local=""
  tmp_span=""
  rm -f "$tmp_rv" "$tmp_cli" "$tmp_rvd" "$tmp_host"
  cp "$src/rv" "$tmp_rv"
  cp "$src/rv-cli" "$tmp_cli"
  cp "$src/rvd" "$tmp_rvd"
  cp "$src/rv-workspace-host" "$tmp_host"
  chmod 755 "$tmp_rv" "$tmp_cli" "$tmp_rvd" "$tmp_host"
  if [ "$os" = "Darwin" ] && [ -f "$src/libswiftCompatibilitySpan.dylib" ]; then
    tmp_span="$bin/.libswiftCompatibilitySpan.dylib.installing"
    rm -f "$tmp_span"
    cp "$src/libswiftCompatibilitySpan.dylib" "$tmp_span"
    chmod 755 "$tmp_span"
  fi
  if [ "$os" = "Linux" ]; then
    tmp_isolation="$bin/.rv-isolation-exec.installing"
    rm -f "$tmp_isolation"
    cp "$src/rv-isolation-exec" "$tmp_isolation"
    chmod 755 "$tmp_isolation"
    # What `sudo rv mcp custodian install` copies into place; nothing runs it from here.
    if [ -x "$src/rv-mcp-custodian" ]; then
      tmp_custodian="$bin/.rv-mcp-custodian.installing"
      rm -f "$tmp_custodian"
      cp "$src/rv-mcp-custodian" "$tmp_custodian"
      chmod 755 "$tmp_custodian"
    fi
  fi
  # Optional: older stages and the Darwin install fixtures omit it. A present
  # helper must land next to rv-workspace-host or contained PTY launches fail closed.
  if [ "$os" = "Darwin" ] && [ "$box_later" = 0 ] && [ -x "$src/rv-pty-claim" ]; then
    tmp_claim="$bin/.rv-pty-claim.installing"
    rm -f "$tmp_claim"
    cp "$src/rv-pty-claim" "$tmp_claim"
    chmod 755 "$tmp_claim"
  fi
  # Optional: older stages omit it. The C hook runs the rv-hook-local
  # beside it only when rvd does not answer, and trusts only that sibling.
  if [ -x "$src/rv-hook-local" ]; then
    tmp_local="$bin/.rv-hook-local.installing"
    rm -f "$tmp_local"
    cp "$src/rv-hook-local" "$tmp_local"
    chmod 755 "$tmp_local"
  fi
  # Optional: older stages omit it. rvd routes the judge through the
  # dev.rv.judge pool and pins its supervisor to the rv-judge beside it.
  if [ "$os" = "Darwin" ] && [ -x "$src/rv-judge" ]; then
    tmp_judge="$bin/.rv-judge.installing"
    rm -f "$tmp_judge"
    cp "$src/rv-judge" "$tmp_judge"
    chmod 755 "$tmp_judge"
  fi

  # Unlink dest first: BSD cp writes through an existing dest symlink. Same
  # directory rename after a successful staging is metadata-only.
  [ "$install_kind" != "upgrade" ] || swapping=1
  rm -f "$bin/rv" "$bin/rv-cli" "$bin/rv-workspace-host"
  mv -f "$tmp_rv" "$bin/rv"
  mv -f "$tmp_cli" "$bin/rv-cli"
  mv -f "$tmp_host" "$bin/rv-workspace-host"
  if [ -n "$tmp_span" ]; then
    rm -f "$bin/libswiftCompatibilitySpan.dylib"
    mv -f "$tmp_span" "$bin/libswiftCompatibilitySpan.dylib"
    tmp_span=""
  fi
  if [ "$os" = "Linux" ]; then
    rm -f "$bin/rv-isolation-exec"
    mv -f "$tmp_isolation" "$bin/rv-isolation-exec"
    tmp_isolation=""
    if [ -n "$tmp_custodian" ]; then
      rm -f "$bin/rv-mcp-custodian"
      mv -f "$tmp_custodian" "$bin/rv-mcp-custodian"
      tmp_custodian=""
    fi
  fi
  if [ -n "$tmp_claim" ]; then
    rm -f "$bin/rv-pty-claim"
    mv -f "$tmp_claim" "$bin/rv-pty-claim"
    tmp_claim=""
  fi
  if [ -n "$tmp_judge" ]; then
    rm -f "$bin/rv-judge"
    mv -f "$tmp_judge" "$bin/rv-judge"
    tmp_judge=""
  fi
  if [ -n "$tmp_local" ]; then
    rm -f "$bin/rv-hook-local"
    mv -f "$tmp_local" "$bin/rv-hook-local"
    tmp_local=""
  fi
  # Optional pair: rv-microvm installs rv-guest-relay into each guest from
  # beside itself. rv-guest-relay is a Linux binary and carries no signature.
  if [ "$os" = "Darwin" ] && [ "$box_later" = 0 ] && [ -x "$src/rv-microvm" ] && [ -x "$src/rv-guest-relay" ]; then
    for helper in rv-microvm rv-guest-relay; do
      tmp_helper="$bin/.$helper.installing"
      rm -f "$tmp_helper"
      cp "$src/$helper" "$tmp_helper"
      chmod 755 "$tmp_helper"
      rm -f "$bin/$helper"
      mv -f "$tmp_helper" "$bin/$helper"
      tmp_helper=""
    done
  fi
  # Optional pair: `rv-macvm prepare` installs rv-macvm-agent from beside itself.
  if [ "$os" = "Darwin" ] && [ "$box_later" = 0 ] && [ -x "$src/rv-macvm" ] && [ -x "$src/rv-macvm-agent" ]; then
    for helper in rv-macvm rv-macvm-agent; do
      tmp_helper="$bin/.$helper.installing"
      rm -f "$tmp_helper"
      cp "$src/$helper" "$tmp_helper"
      chmod 755 "$tmp_helper"
      rm -f "$bin/$helper"
      mv -f "$tmp_helper" "$bin/$helper"
      tmp_helper=""
    done
  fi
  tmp_rv=""
  tmp_cli=""
  tmp_host=""

  # Pack JSON lives next to the binaries (Scripts/release.sh). Swift Build (the
  # SwiftPM default since 6.4) emits *_RVPacks.bundle on every platform; the
  # legacy native build system emits *_RVPacks.resources on Linux. PackRegistry
  # accepts either name.
  for bundle in "$src"/*_RVPacks.bundle "$src"/*_RVPacks.resources; do
    [ -d "$bundle" ] || continue
    name="$(basename "$bundle")"
    rm -rf "${bin:?}/$name"
    cp -R "$bundle" "$bin/$name"
  done

  # Linux Swift runtime libraries ship in rv-swiftlibs-<target>.tar.gz and
  # land beside the binaries, where their $ORIGIN RUNPATH finds them. Their
  # names are generic, so each is recorded in $bin/.rv-swiftlibs: `rv
  # uninstall` removes only recorded names (InstallManifest.swiftLibsListName).
  for lib in "$src"/*.so; do
    [ -f "$lib" ] && [ ! -L "$lib" ] || continue
    name="$(basename "$lib")"
    # On the list first: one cut off halfway has to leave with the rest.
    printf '%s\n' "$name" >> "$bin/.rv-swiftlibs"
    rm -f "$bin/$name"
    cp "$lib" "$bin/$name"
    chmod 755 "$bin/$name"
  done
  if [ -f "$bin/.rv-swiftlibs" ]; then
    sort -u "$bin/.rv-swiftlibs" > "$bin/.rv-swiftlibs.installing" \
      && mv -f "$bin/.rv-swiftlibs.installing" "$bin/.rv-swiftlibs"
  fi

  # The approvals custodian bundle lands in ~/Applications with the same
  # stage-then-swap discipline as the binaries: setup registers it only when
  # the executable is present there.
  if [ "$os" = "Darwin" ] && [ -d "$src/RVApprovals.app" ]; then
    apps_dir="$HOME/Applications"
    mkdir -p "$apps_dir"
    tmp_app="$apps_dir/.RVApprovals.app.installing"
    rm -rf "$tmp_app"
    cp -R "$src/RVApprovals.app" "$tmp_app"
    rm -rf "$apps_dir/RVApprovals.app"
    mv -f "$tmp_app" "$apps_dir/RVApprovals.app"
    tmp_app=""
  fi

  # rvd goes last. The running rvd exits once its binary changes, and launchd
  # (KeepAlive) or systemd (Restart=always) start the new one right away; it
  # must find the new packs, runtime libraries and helpers already in place.
  rm -f "$bin/rvd"
  mv -f "$tmp_rvd" "$bin/rvd"
  tmp_rvd=""
  swapping=""
}

# --- box parts ------------------------------------------------------------------
# Bold pass B2: the guard comes first; what only rv's boxes need comes after
# the verdict. The parts download (or, from a local stage, copy) in the
# background while rv proves the guard; rv shows their bar
# (RV_INSTALL_BOX_PARTS=<dir>: `progress` holds "<bytes> <total>", `status`
# appears at the end as "ok <bytes> <ms>" or "failed"). Each part is checked
# against SHA256SUMS and its signature like the guard, then staged beside
# its place and renamed in. install.sh waits for the job after rv setup.
box_parts="rv-pty-claim rv-microvm rv-guest-relay rv-macvm rv-macvm-agent"
box_later=0
box_state=""
box_pid=""
box_total=0

box_parts_start() {
  [ "$box_later" = 1 ] || return 0
  box_state="$(mktemp -d "${TMPDIR:-/tmp}/rv-box-parts.XXXXXX" 2>/dev/null)" || { box_state=""; return 0; }
  if [ -n "$sums_file" ] && [ -f "$sums_file" ]; then
    cp "$sums_file" "$box_state/SHA256SUMS" 2>/dev/null || :
  fi
  box_total=0
  if [ -z "${RV_INSTALL_BIN:-}" ]; then
    box_total=$((size_claim + size_microvm + size_relay + size_macvm + size_macvm_agent))
  else
    for box_part in $box_parts; do
      box_total=$((box_total + $(bytes_of "$src/$box_part")))
    done
  fi
  printf '0 %s\n' "$box_total" > "$box_state/progress"
  (
    trap - EXIT INT TERM
    if ( box_parts_job ) > "$box_state/log" 2>&1 < /dev/null; then
      :
    else
      printf 'failed\n' > "$box_state/status.next" && mv -f "$box_state/status.next" "$box_state/status"
    fi
  ) &
  box_pid=$!
}

# One part from $part_src into $bin: copied beside its place, then renamed
# in. Every command is checked here because `set -e` is off in the job (an
# `if` runs it): a copy a full disk cut short must not take the part's name.
place_box_part() {
  if rm -f "$bin/.$1.installing" \
    && cp "$part_src/$1" "$bin/.$1.installing" \
    && chmod 755 "$bin/.$1.installing" \
    && mv -f "$bin/.$1.installing" "$bin/$1"; then
    return 0
  fi
  rm -f "$bin/.$1.installing"
  return 1
}

# 0 when the job should download part $1, whose size is $2. A repair has set
# the size of every part that is already there to 0.
box_part_wanted() {
  if [ "$install_kind" = "repair" ]; then
    [ "$2" -gt 0 ]
  else
    release_has "$1-$target" "$2"
  fi
}

# The background job. It runs in its own subshell: no spinner, no
# terminal, and the guard's download directory is already gone.
box_parts_job() {
  motion=0
  step_open=0
  spin_pid=""
  tmp_fetch=""
  box_started="$(now_ms)"
  guard_unsigned=$release_unsigned
  progress_update() {
    printf '%s %s\n' "$progress_have" "$progress_total" > "$box_state/progress.next" \
      && mv -f "$box_state/progress.next" "$box_state/progress"
  }
  progress_base=0
  progress_have=0
  progress_total=$box_total
  if [ -z "${RV_INSTALL_BIN:-}" ]; then
    sums_file=""
    [ ! -f "$box_state/SHA256SUMS" ] || sums_file="$box_state/SHA256SUMS"
    if [ -z "$sums_file" ] && [ "${RV_INSTALL_SKIP_CHECKSUMS:-}" != "1" ]; then
      exit 1
    fi
    part_src="$box_state/download"
    mkdir -p "$part_src"
    if box_part_wanted rv-pty-claim "$size_claim"; then
      download_release_asset "$part_src" "rv-pty-claim-$target" "$size_claim" "rv-pty-claim"
    fi
    if box_part_wanted rv-microvm "$size_microvm" && box_part_wanted rv-guest-relay "$size_relay"; then
      download_release_asset "$part_src" "rv-microvm-$target" "$size_microvm" "rv-microvm"
      download_release_asset "$part_src" "rv-guest-relay-$target" "$size_relay" "rv-guest-relay"
    fi
    if box_part_wanted rv-macvm "$size_macvm" && box_part_wanted rv-macvm-agent "$size_macvm_agent"; then
      download_release_asset "$part_src" "rv-macvm-$target" "$size_macvm" "rv-macvm"
      download_release_asset "$part_src" "rv-macvm-agent-$target" "$size_macvm_agent" "rv-macvm-agent"
    fi
    for box_part in $box_parts; do
      [ ! -f "$part_src/$box_part" ] || chmod 755 "$part_src/$box_part"
    done
    if [ "$install_kind" = "repair" ]; then
      # Nothing was downloaded: the guard is the one already in place.
      verify_release_signatures "$bin" rv rv-cli rvd rv-workspace-host
      guard_unsigned=$release_unsigned
      release_unsigned=0
    fi
    # rv-guest-relay is a Linux binary and carries no signature.
    verify_release_signatures "$part_src" rv-pty-claim rv-microvm rv-macvm rv-macvm-agent
    # Never a mix: box parts signed differently from the guard don't land.
    [ "$release_unsigned" = "$guard_unsigned" ] || exit 1
  else
    part_src="$src"
  fi
  box_placed=0
  for box_part in $box_parts; do
    case "$box_part" in
      rv-microvm|rv-guest-relay) [ -x "$part_src/rv-microvm" ] && [ -x "$part_src/rv-guest-relay" ] || continue ;;
      rv-macvm|rv-macvm-agent) [ -x "$part_src/rv-macvm" ] && [ -x "$part_src/rv-macvm-agent" ] || continue ;;
      *) [ -x "$part_src/$box_part" ] || continue ;;
    esac
    place_box_part "$box_part" || exit 1
    box_placed=$((box_placed + $(bytes_of "$bin/$box_part")))
    if [ -n "${RV_INSTALL_BIN:-}" ]; then
      progress_have=$box_placed
      progress_update
    fi
  done
  rm -rf "$box_state/download"
  printf 'ok %s %s\n' "$box_placed" "$(($(now_ms) - box_started))" > "$box_state/status.next"
  mv -f "$box_state/status.next" "$box_state/status"
}

# After rv setup: the parts finish landing before the installer ends.
box_parts_wait() {
  [ -n "$box_pid" ] || return 0
  wait "$box_pid" 2>/dev/null || :
  box_pid=""
  [ -z "$box_state" ] || rm -rf "$box_state"
  box_state=""
}

# `rv` tells a person whose box parts didn't land to run the installer again
# (SetupScreen.boxParts), and that run is a repair: fetch the parts that are
# missing, checked like the guard's. Nothing is fetched when all are there.
# Never fatal: the guard is on without them.
repair_box_parts() {
  [ "$os" = "Darwin" ] || return 0
  box_missing=""
  for box_part in $box_parts; do
    [ -x "$bin/$box_part" ] || box_missing="$box_missing $box_part"
  done
  [ -n "$box_missing" ] || return 0
  step_begin "Getting box parts"
  box_log="$tmp_fetch/box-parts.log"
  # In a subshell: a refused checksum file ends this step, not the repair.
  if ( trap - EXIT INT TERM
    motion=0 step_open=0 spin_pid=""
    fetch_checksums
    verify_checksums_signature ) 2> "$box_log"; then
    [ "${RV_INSTALL_SKIP_CHECKSUMS:-}" = "1" ] || sums_file="$tmp_fetch/SHA256SUMS"
  else
    box_parts_missed
    return 0
  fi
  box_part_sizes
  for box_part in $box_missing; do
    case "$box_part" in
      rv-pty-claim) box_part_size=$size_claim ;;
      rv-microvm) box_part_size=$size_microvm ;;
      rv-guest-relay) box_part_size=$size_relay ;;
      rv-macvm) box_part_size=$size_macvm ;;
      *) box_part_size=$size_macvm_agent ;;
    esac
    # The release lists it but didn't say its size: the network, not an
    # older release without the part.
    if [ "$box_part_size" = 0 ] && release_lists "$box_part-$target"; then
      box_parts_missed
      return 0
    fi
  done
  [ ! -x "$bin/rv-pty-claim" ] || size_claim=0
  if [ -x "$bin/rv-microvm" ] && [ -x "$bin/rv-guest-relay" ]; then size_microvm=0 size_relay=0; fi
  if [ -x "$bin/rv-macvm" ] && [ -x "$bin/rv-macvm-agent" ]; then size_macvm=0 size_macvm_agent=0; fi
  if [ $((size_claim + size_microvm + size_relay + size_macvm + size_macvm_agent)) = 0 ]; then
    step_done "Checked the box parts"
    return 0
  fi
  box_later=1
  box_parts_start
  while [ -n "$box_pid" ] && [ ! -f "$box_state/status" ] && kill -0 "$box_pid" 2>/dev/null; do
    read -r progress_have progress_total < "$box_state/progress" || :
    progress_update
    sleep 0.1
  done
  box_status=""
  if [ -n "$box_state" ]; then
    box_status="$(cat "$box_state/status" 2>/dev/null)" || :
    cat "$box_state/log" >> "$box_log" 2>/dev/null || :
  fi
  box_parts_wait
  case "$box_status" in
    "ok "[1-9]*)
      box_status="${box_status#ok }"
      step_done "Got the box parts" "$(megabytes "${box_status%% *}") MB"
      cat "$box_log" >&2
      ;;
    *) box_parts_missed ;;
  esac
}

box_parts_missed() {
  step_watch "Couldn't get the box parts"
  say_detail "the guard is on; boxes need them"
  cat "$box_log" >&2
  hint "Get them:" "curl -fsSL rykanv.com/install | sh"
}

# Step 5: rv on PATH. When $bin is not on PATH, one line goes into the login
# shell's own file, tagged so `rv uninstall` can take out exactly that line.
# Never twice; RV_INSTALL_NO_PATH=1 skips it.
path_marker="# added by rv installer"
path_line='export PATH="$HOME/.local/bin:$PATH"'

path_added=0
path_by_hand() {
  say "$lead${o_amber}◐$o_reset rv isn't on your PATH yet"
  say_detail "$1"
  say "$lead  $o_blue$path_line$o_reset"
}

add_to_path() {
  ana_step="path"
  [ "${RV_INSTALL_NO_PATH:-}" != "1" ] || return 0
  case ":${PATH:-}:" in
    *":$bin:"*|*":$bin/:"*) return 0 ;;
  esac
  rc=""
  case "${SHELL:-}" in
    */zsh|zsh) rc="${ZDOTDIR:-$HOME}/.zshrc" ;;
    */bash|bash)
      if [ "$os" = "Darwin" ]; then rc="$HOME/.bash_profile"; else rc="$HOME/.bashrc"; fi
      ;;
    */fish|fish)
      rc="${XDG_CONFIG_HOME:-$HOME/.config}/fish/conf.d/rv.fish"
      path_line='set -gx PATH "$HOME/.local/bin" $PATH'
      ;;
  esac
  if [ -z "$rc" ]; then
    path_by_hand "add this line to your shell file:"
    return 0
  fi
  if [ -f "$rc" ] && grep -F "$path_marker" "$rc" >/dev/null 2>&1; then
    return 0
  fi
  path_written=0
  if { [ ! -e "$rc" ] || [ -w "$rc" ]; } && mkdir -p "$(dirname "$rc")" 2>/dev/null; then
    path_gap=""
    if [ -s "$rc" ] && [ -n "$(tail -c 1 "$rc" 2>/dev/null)" ]; then
      path_gap="
"
    fi
    if printf '%s%s %s\n' "$path_gap" "$path_line" "$path_marker" >> "$rc" 2>/dev/null; then
      path_written=1
    fi
  fi
  if [ "$path_written" = 1 ] && [ "$bold" = 1 ]; then
    # rv's one next step says to open a new tab (RV_INSTALL_PATH_ADDED).
    path_added=1
  elif [ "$path_written" = 1 ]; then
    say_detail "added it to PATH in $(tilde "$rc")"
  else
    path_by_hand "$(tilde "$rc") is read-only; add this line to your shell file:"
  fi
}

# Setup said rvd did not answer (75) or let the test stop through (70): the
# old version goes back, and its own setup restarts the old rvd (its output
# is not this run's story).
put_back_previous() {
  step_begin "Putting $old_version back"
  if restore_previous && RV_FROM_INSTALL=rollback "$bin/rv" "$@" > /dev/null; then
    step_done "Put $old_version back, rvd is answering"
    say ""
    say "${o_bold}◆ rv $old_version$o_reset is still guarding $machine_word. Nothing was lost."
    say "$o_grey>$o_reset What went wrong: $o_blue""rv doctor$o_reset"
    exit 75
  fi
  fail "Couldn't put $old_version back"
  hint "" "rv doctor"
  exit 1
}

# The last step is rv setup's (run, never exec'd: an upgrade must see how it
# ended). It prints everything from "Starting rvd" on; nothing follows a
# setup that worked. Exit 75 means rvd did not answer within 10 s.
finish_install() {
  ana_step="setup"
  # Everything is copied out of the download directory by now.
  # Best effort: with everything installed, a failed rm must not stop setup.
  cleanup || :
  tmp_fetch=""
  tmp_models=""
  set -- setup
  if [ "${RV_INSTALL_MODE:-}" = "observe" ]; then
    set -- setup --observe
  fi
  setup_status=0
  case "$install_kind" in
    upgrade)
      if [ "$bold" = 1 ]; then
        # Header, blank line, then every row install.sh and the rehearsal
        # painted: rv folds them into its verdict ("ROWS,ROWS,STEPS").
        painted="$((rows_painted + 2)),$rows_painted,$steps_painted"
        [ "$dirty" = 0 ] || painted="0,0"
        RV_FROM_INSTALL=upgrade RV_INSTALL_FROM_VERSION="$old_version" RV_INSTALL_STARTED_AT="$install_started_at" \
          RV_INSTALL_PAINTED="$painted" RV_INSTALL_NEW_VERSION="$new_version" RV_INSTALL_PLATFORM="$platform" \
          RV_INSTALL_PATH_ADDED="$path_added" RV_INSTALL_CHANGED="${rehearse_changed:-0}" \
          "$bin/rv" "$@" || setup_status=$?
      else
        RV_FROM_INSTALL=upgrade RV_INSTALL_FROM_VERSION="$old_version" RV_INSTALL_STARTED_AT="$install_started_at" \
          "$bin/rv" "$@" || setup_status=$?
      fi
      ;;
    repair)
      RV_FROM_INSTALL=repair RV_INSTALL_STARTED_AT="$install_started_at" "$bin/rv" "$@" || setup_status=$?
      ;;
    *)
      if [ "$bold" = 1 ]; then
        # Header, blank line, the guard's step: rv rewrites the header with
        # its ON pill and folds the guard's step into its verdict, unless
        # something above can't be counted (RV_INSTALL_PAINTED=0,0).
        painted="3,1"
        [ "$dirty" = 0 ] || painted="0,0"
        RV_FROM_INSTALL=1 RV_INSTALL_STARTED_AT="$install_started_at" RV_INSTALL_PAINTED="$painted" \
          RV_INSTALL_NEW_VERSION="$new_version" RV_INSTALL_PLATFORM="$platform" \
          RV_INSTALL_PATH_ADDED="$path_added" RV_INSTALL_BOX_PARTS="$box_state" \
          "$bin/rv" "$@" || setup_status=$?
        box_parts_wait
      else
        RV_FROM_INSTALL=1 RV_INSTALL_STARTED_AT="$install_started_at" "$bin/rv" "$@" || setup_status=$?
      fi
      ;;
  esac
  if [ "$setup_status" = 0 ]; then
    if [ "$install_kind" = "upgrade" ]; then
      shelve_previous 2>/dev/null || :
      rm -rf "$aside" "$versions/.$old_version.installing" 2>/dev/null || :
    fi
    exit 0
  fi
  # 75: the new rvd did not answer. 70: it answered but let the test stop
  # through. Either way the new version is not guarding, so the old one
  # goes back (never switch on a fail).
  if [ "$install_kind" = "upgrade" ] && { [ "$setup_status" = 75 ] || [ "$setup_status" = 70 ]; }; then
    put_back_previous "$@"
  fi
  exit "$setup_status"
}

# --- main ----------------------------------------------------------------------

if [ -n "${RV_INSTALL_BIN:-}" ]; then
  src="$RV_INSTALL_BIN"
  [ -x "$src/rv" ] && [ -x "$src/rv-cli" ] && [ -x "$src/rvd" ] && [ -x "$src/rv-workspace-host" ] || {
    refuse "RV_INSTALL_BIN must contain executable rv, rv-cli, rvd, and rv-workspace-host"
  }
  new_version="$(version_of "$src/rv")"
else
  ana_step="linux_runtime"
  check_linux_runtime
  ana_step="find_release"
  tmp_fetch="$(mktemp -d "${TMPDIR:-/tmp}/rv-install.XXXXXX")"
  # The first line shows at once: finding the release is a round trip,
  # and nothing may sit lifeless before the header. Its spinner is wiped
  # once the header can say what this run is.
  [ "$motion" = 0 ] || step_begin "Finding the newest rv"
  resolve_release_tag
  if [ "$step_open" = 1 ]; then
    spin_stop
    step_open=0
  fi
  new_version="${release_tag#v}"
fi

if [ -x "$bin/rv" ]; then
  old_version="$(version_of "$bin/rv")"
fi
# Same version from a release: a repair (nothing downloaded). A local stage
# always installs, since a rebuilt stage keeps its version.
if [ -n "$old_version" ] && [ -n "$new_version" ]; then
  if [ "$old_version" != "$new_version" ]; then
    install_kind=upgrade
  elif [ -z "${RV_INSTALL_BIN:-}" ]; then
    install_kind=repair
  fi
fi

# Fresh installs and upgrades get the bold look (RV_INSTALL_PLAIN=1 keeps
# the old one). Only a fresh install fetches the box parts after the verdict.
if [ "$install_kind" != "repair" ] && [ "${RV_INSTALL_PLAIN:-}" != "1" ]; then
  bold=1
  lead="  "
  [ "$os" != "Darwin" ] || [ "$install_kind" != "fresh" ] || box_later=1
fi
guard_bytes=0
guard_words="local build"

# Above the header: rv counts the rows it may rewrite from the header down.
if [ -n "${RV_INSTALL_TRUST_MANIFEST+set}" ]; then
  warn "RV_INSTALL_TRUST_MANIFEST is set: the trust-manifest check uses test override path $trust_manifest, not the path hooks read"
fi
dirty=0
print_header

if [ "$install_kind" = "repair" ]; then
  repair_box_parts
  repair_model_bundle
fi
if [ "$install_kind" != "repair" ]; then
  if [ -z "${RV_INSTALL_BIN:-}" ]; then
    ana_step="download"
    download_release
    ana_step="verify"
    check_release
  else
    ana_step="local_stage"
    [ "$bold" = 0 ] || step_begin "Getting the guard"
    check_stage
    for guard_part in "$src"/*; do
      case "$(basename "$guard_part")" in
        rv-pty-claim|rv-microvm|rv-guest-relay|rv-macvm|rv-macvm-agent)
          [ "$box_later" = 0 ] || continue
          ;;
      esac
      [ ! -f "$guard_part" ] || guard_bytes=$((guard_bytes + $(bytes_of "$guard_part")))
    done
  fi
  if [ "$bold" = 1 ] && [ "$install_kind" = "upgrade" ]; then
    # The guard is here and checked: its step ends before the rehearsal.
    step_done "Got the guard" "$(megabytes "$guard_bytes") MB · $guard_words"
  fi
  ana_step="rehearse"
  rehearse_upgrade
  if [ "$install_kind" = "upgrade" ] && [ "$os" = "Darwin" ]; then
    stop_idle_box_helpers
  fi
  ana_step="stage"
  install_step
  box_parts_start
fi
add_to_path
finish_install
