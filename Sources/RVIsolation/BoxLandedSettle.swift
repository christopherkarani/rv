#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// After a box lands, the folder on the Mac is the truth for every name
/// the box held.
///
/// The guest's refresh (`rv-box-init`, "Live folder") keeps a name as the
/// box's own when the box changed it since the Mac last gave it, and the
/// sync state only learns what the Mac gave at a boot. A landing brings
/// the box's version to the Mac, but the state still says the box changed
/// it. So a file you then put back on the Mac (`git checkout`, `rv undo`)
/// looked unchanged to the next refresh: the box kept its old edit, and
/// the next landing brought the reverted line back.
///
/// The fix: a landing leaves ``BoxProjectVMLayout/homecomingLanded`` when
/// everything the box held came home (``BoxHomeProof``), and the next boot
/// of that box first records the box's whole tree as what
/// the Mac gave (``script``), before `rv-box-init` refreshes. A name the
/// Mac holds differently since then is the Mac's change and comes in; a
/// name the box deleted that the Mac still has comes back. It runs from
/// rv's side, so it needs no new agent image.
package enum BoxLandedSettle {
    /// At a boot: whether this boot settles first. A mark is claimed
    /// (renamed) so a landing meanwhile leaves a new one for the next
    /// boot; a claim a failed boot left stays until a boot succeeds
    /// (``finish(layout:)``). A mark holds only while no agent started since
    /// the work it speaks for: a later agent's edits may be in the VM alone,
    /// and a settle would call them the Mac's.
    package static func claim(layout: BoxProjectVMLayout) -> Bool {
        _ = rename(layout.homecomingLanded, layout.homecomingLandedClaimed)
        guard let landed = BoxHomeProof.read(layout.homecomingLandedClaimed),
            landed == BoxHomeProof.session(layout: layout)
        else {
            unlink(layout.homecomingLandedClaimed)
            return false
        }
        return true
    }

    /// After a boot that settled: the claim is spent.
    package static func finish(layout: BoxProjectVMLayout) {
        unlink(layout.homecomingLandedClaimed)
    }

    /// The guest init's argv when this boot settles first: the script as
    /// root, then `initArguments` (``BoxVMBootPlan/initArguments``). A
    /// failed settle says so in one line and the refresh runs as before.
    package static func initArguments(_ initArguments: [String]) -> [String] {
        ["/bin/sh", "-c", script, "rv-box-settle", BoxGuestPlan.projectTree, BoxGuestPlan.syncState] + initArguments
    }

    /// `sh -c script name <tree> <state> <init argv...>`. Records every name
    /// in `<tree>` with the box's current content and stamp in the format
    /// `rv-box-init` keeps (`record_all`: path, kind, content id, box
    /// stamp), leaving out what its listing leaves out, and what is inside
    /// a linked worktree the agent made (``BoxGuestPlan/isLinkedWorktreeMarker(_:)``):
    /// no landing brings that home, so it stays the box's own. Only when the state
    /// file is there (a seeded box), never through a link: the temporary
    /// file is made new (mktemp) in the state's own folder.
    package static var script: String {
        var prunes = ""
        for name in BoxGuestPlan.copySkippedFolders { prunes += " -o -name '\(name)'" }
        for top in volumeBookkeeping + ownPaths { prunes += " -o -path './\(top)'" }
        return """
            set -u
            tree=$1 state=$2
            shift 2
            settle() {
                dir=${state%/*}
                for p in "$dir" "$tree" "$state"; do [ -L "$p" ] && return 1; done
                [ -d "$tree" ] && [ -f "$state" ] || return 0
                tab=$(printf '\\t')
                nl='
            '
                scratch=$(mktemp -d) || return 1
                if (cd "$tree" && LC_ALL=C find . -xdev -mindepth 1 \\( -name "*$nl*" -o -name "*$tab*" \\
                        -o -name '*\\\\*' -o -lname "*$nl*" -o -lname "*$tab*"\(prunes) \\) -prune -o \\
                        \\( -type f -o -type d -o -type l \\) -printf '%P\\t%y\\t%m %s %T@\\t%l\\n') > "$scratch/all" \\
                    && RV_TREE="$tree" awk -F '\\t' '
                        function linked(path, stamp,   s, line, file) {
                            split(stamp, s, " ")
                            if (s[2] > 4096) return 0
                            file = ENVIRON["RV_TREE"] "/" path
                            line = ""
                            getline line < file
                            close(file)
                            return line ~ /^gitdir:.*\\/worktrees\\/[^\\/]+\\/*[ \\t\\r]*$/
                        }
                        FNR == NR {
                            if ($2 == "f" && $1 ~ /\\/\\.git$/ && linked($1, $3)) inside[substr($1, 1, length($1) - 4)] = 1
                            next
                        }
                        { for (folder in inside) if (index($1, folder) == 1) next; print }
                        ' "$scratch/all" "$scratch/all" > "$scratch/list" \\
                    && awk -F '\\t' '$2 == "f" { print $1 }' "$scratch/list" \\
                        | (cd "$tree" && LC_ALL=C xargs -r -d '\\n' sha256sum --) > "$scratch/hash" \\
                    && awk -F '\\t' '
                        FILENAME == ARGV[1] { hash[substr($0, 67)] = substr($0, 1, 64); next }
                        {
                            split($3, s, " ")
                            if ($2 == "f") { if (!($1 in hash)) exit 1; print $1 "\\tf\\tf:" s[1] ":" hash[$1] "\\tf " $3 }
                            else if ($2 == "d") print $1 "\\td\\td:" s[1] "\\td " s[1]
                            else print $1 "\\tl\\tl:" $4 "\\tl " $4
                        }' "$scratch/hash" "$scratch/list" > "$scratch/state" \\
                    && temporary=$(mktemp "$dir/.rv-synced.XXXXXX") \\
                    && cat "$scratch/state" > "$temporary" && chmod 600 "$temporary" && mv -f "$temporary" "$state"
                then
                    rm -rf "$scratch"
                    return 0
                fi
                rm -rf "$scratch"
                [ -n "${temporary:-}" ] && rm -f "$temporary"
                return 1
            }
            settle || echo "rv-box-init: could not record what came home; the box keeps its own changes" >&2
            exec "$@"
            """
    }

    /// Top-level Mac volume bookkeeping `rv-box-init` never lists.
    static let volumeBookkeeping = [
        ".fseventsd", ".Trashes", ".Spotlight-V100", ".TemporaryItems", ".DocumentRevisions-V100", ".vol",
        ".HFS+ Private Directory Data", ".apdisk", ".metadata_never_index",
    ]
    /// Each checkout's worktree records and rv's own seat refs.
    static let ownPaths = [".git/worktrees"] + BoxGuestPlan.seatRefFolders
}

extension BoxProjectVMLayout {
    /// Left by a landing: the next boot records the box's tree as what the
    /// Mac gave before it refreshes (``BoxLandedSettle``).
    package var homecomingLanded: String { "\(homecoming)/landed" }
    /// The mark a boot took, until that boot succeeds.
    package var homecomingLandedClaimed: String { "\(homecoming)/landed.claimed" }
}
