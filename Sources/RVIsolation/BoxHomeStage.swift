import Foundation

/// How rv's box home files reach the guest home disk. Per launch, the host
/// stages the files `BoxAgentLaunchPlan` chose (settings, the login's
/// stand-in such as Codex's `auth.json`, git) into
/// `<homeStage>/<token>/owned` and `.../copied`; the warm VM sees that
/// folder read-only, and before the agent starts `rv-box-init --home`
/// copies it into the home **as the guest user** (never root, so a link
/// the agent planted can only redirect its own writes), with no link
/// followed in the home:
/// - `owned`: rv-managed stand-ins and routing, replaced every launch (a
///   stale placeholder never works); an entry that is not a regular file
///   is left alone.
/// - `copied`: the user's own settings, written only when the home has no
///   entry by that name, so what the agent changed in the box wins.
package enum BoxHomeStage {
    package static let guestDirectory = "/run/rv/home-stage"
    package static let ownedFolder = "owned"
    package static let copiedFolder = "copied"
    /// `rv-stand-in`, base64url: the signature segment of rv's stand-in
    /// Codex tokens (``CodexChatGPTLogin``), which no real token carries.
    package static let codexStandInSignature = "cnYtc3RhbmQtaW4"

    /// 16...64 lowercase hex digits, safe as one folder name.
    package static func isToken(_ token: String) -> Bool {
        (16...64).contains(token.utf8.count)
            && token.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    /// Guest argv, run as the image's user, that copies launch `token`'s
    /// files into `home`. Nil for a token that is not one.
    package static func guestArguments(token: String, home: String) -> [String]? {
        guard isToken(token), home.hasPrefix("/") else { return nil }
        return [BoxVMBoot.initPath, "--home", "\(guestDirectory)/\(token)", home]
    }

    /// Guest argv, run as the image's user before ``guestArguments``, that
    /// undoes what a box stopped before its disks were flushed left behind:
    /// files with their length but only zero bytes (or none). A copied
    /// file that is damaged while rv's staged copy is not goes, so the copy
    /// writes it again (the damaged manifest no longer vouches for it), and
    /// so do a damaged manifest and OpenCode's `service.json`, which
    /// OpenCode refuses to start over. Nothing behind a link is touched.
    /// So does rv's stand-in Codex login an earlier launch left, when this
    /// launch brings none (the sign-in was refused or signed out): Codex
    /// would send ChatGPT a token that isn't one and say "log out and sign
    /// in again", where rv's own line names the fix. A login Codex made
    /// itself never carries the stand-in's signature and stays.
    package static func repairArguments(token: String, home: String) -> [String]? {
        guard isToken(token), home.hasPrefix("/") else { return nil }
        return ["/bin/sh", "-c", repairScript, "rv-home-repair", "\(guestDirectory)/\(token)", home]
    }

    /// `$1` the stage, `$2` the home. See ``repairArguments(token:home:)``.
    package static let repairScript = #"""
        stage=$1 home=$2
        damaged() {
            [ -f "$1" ] && [ ! -L "$1" ] && [ "$(tr -d '\000' < "$1" | head -c 1 | wc -c | tr -d ' ')" = 0 ]
        }
        unlinked() {
            parent=$(dirname "$1")
            [ "$(cd "$parent" 2>/dev/null && pwd -P)" = "$parent" ]
        }
        drop() {
            if damaged "$1" && unlinked "$1"; then rm -f "$1"; fi
        }
        if [ -d "$stage/copied" ] && cd "$stage/copied"; then
            find . -type f | while IFS= read -r relative; do
                relative=${relative#./}
                case "/$relative/" in */../*|*/./*|//) continue ;; esac
                [ -s "$relative" ] && ! damaged "$relative" || continue
                drop "$home/$relative"
            done
        fi
        drop "$home/.cache/rv/home-manifest"
        drop "$home/.config/opencode/service.json"
        auth="$home/.codex/auth.json"
        if [ ! -e "$stage/owned/.codex/auth.json" ] && [ -f "$auth" ] && [ ! -L "$auth" ] && unlinked "$auth" \
            && grep -q '\#(codexStandInSignature)' "$auth"; then rm -f "$auth"; fi
        exit 0
        """#

    /// Whether a home-relative path can travel to the guest copy, which
    /// reads one path per line: no control characters, no `.`/`..`.
    package static func isStageablePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && path.utf8.count <= 1024
            && path.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7f }
            && path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}
