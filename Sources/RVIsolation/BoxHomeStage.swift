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

    /// The guest's Python, in the agent image beside `rv-box-init`.
    package static let python = "/usr/bin/python3"

    /// Root argv, once a boot before any agent: the folders the image's
    /// build left in /tmp as root go (24 Dec 2026: OpenCode told an agent
    /// to use /tmp/opencode, which `opencode --version` made as root while
    /// the image was built, so the agent could not write there; Pi's
    /// `--version` leaves /tmp/node-compile-cache the same way). Each is
    /// an agent's own scratch, made again as the guest user. Only a folder
    /// root owns that is not a link goes. Best effort: it always exits 0.
    package static let scratchArguments = [python, "-I", "-c", scratchScript, "/tmp", "opencode", "node-compile-cache"]

    package static let scratchScript = #"""
        import os, shutil, stat, sys
        base = sys.argv[1]
        for name in sys.argv[2:]:
            path = os.path.join(base, name)
            try:
                st = os.lstat(path)
            except OSError:
                continue
            if stat.S_ISDIR(st.st_mode) and st.st_uid == 0:
                shutil.rmtree(path, ignore_errors=True)
        """#

    /// Guest argv, run as the image's user, that copies launch `token`'s
    /// files into `home` (``copyScript``). Nil for a token that is not one.
    package static func guestArguments(token: String, home: String) -> [String]? {
        guard isToken(token), home.hasPrefix("/") else { return nil }
        return [python, "-I", "-c", copyScript, "\(guestDirectory)/\(token)", home]
    }

    /// `$1` the stage, `$2` the home: what `rv-box-init --home` does, in one
    /// process. The shell version forked about ten programs a file, and
    /// Chris's skills made that 33 s of a 37 s start, past rv's 45 s
    /// start deadline on a busy Mac (23 Dec 2026); this takes about 1 s
    /// the first time and 0.2 s after.
    /// - `owned` files are replaced every launch; one whose place in the
    ///   home is not a regular file is left alone.
    /// - `copied` files are written only where the home has none, or where
    ///   the home still holds what rv copied last (the manifest's hash):
    ///   what the agent changed in the box wins.
    /// - No link in a home path is followed; never as root.
    package static let copyScript = #"""
        import hashlib, os, sys
        stage, home = sys.argv[1], sys.argv[2]
        def fail(message):
            sys.stderr.write("rv-box-init: " + message + "\n")
            sys.exit(1)
        def absolute(path):
            if not path.startswith("/"):
                fail("not an absolute path: " + path)
            if "/../" in "/" + path + "/" or "/./" in "/" + path + "/":
                fail("path has . or .. segments: " + path)
            if "//" in path:
                fail("path has an empty segment: " + path)
        def has_link(path):
            prefix = ""
            for part in path.strip("/").split("/"):
                if not part:
                    continue
                prefix += "/" + part
                if os.path.islink(prefix):
                    return True
            return False
        def digest(path):
            hashed = hashlib.sha256()
            with open(path, "rb") as handle:
                for block in iter(lambda: handle.read(1 << 20), b""):
                    hashed.update(block)
            return hashed.hexdigest()
        def note(relative, why):
            sys.stderr.write("rv-box-init: left " + relative + " alone: " + why + "\n")
        if os.getuid() == 0:
            fail("--home copies as the guest user, not root")
        absolute(stage)
        absolute(home)
        if not os.path.isdir(stage):
            fail("no staged home at " + stage)
        if not os.path.isdir(home) or has_link(home):
            fail("home " + home + " is not a plain directory")
        os.umask(0o077)
        # What rv last copied into the home, one "sha256<TAB>path" per line: a copied
        # file the agent has not touched since (same hash) follows the Mac's newer
        # version; one the agent changed stays as the agent left it.
        manifest = home + "/.cache/rv/home-manifest"
        known = {}
        if os.path.isfile(manifest) and not has_link(manifest):
            with open(manifest, "r", encoding="utf-8", errors="surrogateescape") as handle:
                for line in handle.read().split("\n"):
                    fields = line.split("\t")
                    if len(fields) >= 2 and fields[1] not in known:
                        known[fields[1]] = fields[0]
        recorded = []
        for kind in ("owned", "copied"):
            top = stage + "/" + kind
            if not os.path.isdir(top) or os.path.islink(top):
                continue
            for folder, folders, files in os.walk(top):
                folders[:] = [name for name in folders if not os.path.islink(os.path.join(folder, name))]
                for name in files:
                    source = os.path.join(folder, name)
                    relative = os.path.relpath(source, top)
                    if "\n" in relative or not os.path.isfile(source) or os.path.islink(source):
                        continue
                    if "/../" in "/" + relative + "/" or "/./" in "/" + relative + "/":
                        continue
                    dest = home + "/" + relative
                    if has_link(dest):
                        note(relative, "its path goes through a link")
                        continue
                    if os.path.exists(dest):
                        if kind == "copied":
                            if not os.path.isfile(dest):
                                continue
                            last = known.get(relative, "")
                            try:
                                now = digest(dest)
                            except OSError:
                                now = ""  # Closed to rv by the agent: its own.
                            # Unknown to rv, or changed in the box: the agent's.
                            if not last or last != now:
                                if last:
                                    recorded.append(last + "\t" + relative + "\n")
                                continue
                            if digest(source) == now:
                                recorded.append(now + "\t" + relative + "\n")
                                continue
                        if not os.path.isfile(dest):
                            note(relative, "not a regular file")
                            continue
                    parent = os.path.dirname(dest)
                    os.makedirs(parent, exist_ok=True)
                    if has_link(dest):
                        note(relative, "its path goes through a link")
                        continue
                    temporary = parent + "/.rv-home.%d.tmp" % os.getpid()
                    if os.path.lexists(temporary):
                        os.remove(temporary)
                    with open(source, "rb") as reading, open(temporary, "xb") as writing:
                        for block in iter(lambda: reading.read(1 << 20), b""):
                            writing.write(block)
                    os.chmod(temporary, 0o600)
                    os.replace(temporary, dest)
                    if kind == "copied":
                        recorded.append(digest(source) + "\t" + relative + "\n")
        # Replaces the manifest (temp file, then rename); never through a link.
        folder = home + "/.cache/rv"
        try:
            os.makedirs(folder, exist_ok=True)
        except OSError:
            sys.exit(0)
        if has_link(folder):
            sys.exit(0)
        temporary = folder + "/.home-manifest.%d.tmp" % os.getpid()
        if os.path.lexists(temporary):
            os.remove(temporary)
        with open(temporary, "x", encoding="utf-8", errors="surrogateescape") as handle:
            handle.write("".join(recorded))
        os.chmod(temporary, 0o600)
        os.replace(temporary, folder + "/home-manifest")
        """#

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
        return [python, "-I", "-c", repairScript, "\(guestDirectory)/\(token)", home, codexStandInSignature]
    }

    /// `$1` the stage, `$2` the home, `$3` the stand-in signature. See
    /// ``repairArguments(token:home:)``. Best effort: it always exits 0.
    package static let repairScript = #"""
        import os, sys
        stage, home, signature = sys.argv[1], sys.argv[2], sys.argv[3].encode()
        def damaged(path):
            if not os.path.isfile(path) or os.path.islink(path):
                return False
            try:
                with open(path, "rb") as handle:
                    for block in iter(lambda: handle.read(1 << 16), b""):
                        if block.strip(b"\0"):
                            return False
            except OSError:
                return False
            return True
        def unlinked(path):
            parent = os.path.dirname(path)
            return os.path.isdir(parent) and os.path.realpath(parent) == parent
        def drop(path):
            if damaged(path) and unlinked(path):
                os.remove(path)
        try:
            copied = stage + "/copied"
            if os.path.isdir(copied):
                for folder, folders, files in os.walk(copied):
                    folders[:] = [name for name in folders if not os.path.islink(os.path.join(folder, name))]
                    for name in files:
                        source = os.path.join(folder, name)
                        relative = os.path.relpath(source, copied)
                        if "/../" in "/" + relative + "/" or "/./" in "/" + relative + "/":
                            continue
                        if os.path.islink(source) or not os.path.isfile(source) or os.path.getsize(source) == 0 or damaged(source):
                            continue
                        drop(home + "/" + relative)
            drop(home + "/.cache/rv/home-manifest")
            drop(home + "/.config/opencode/service.json")
            auth = home + "/.codex/auth.json"
            if not os.path.lexists(stage + "/owned/.codex/auth.json") and os.path.isfile(auth) and not os.path.islink(auth) \
                    and unlinked(auth):
                with open(auth, "rb") as handle:
                    if signature in handle.read():
                        os.remove(auth)
        except OSError:
            pass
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
