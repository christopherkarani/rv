#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import CRVLinux
import Glibc
#endif

/// Renames `from` to `to`, each a name in an open folder (or a path, with
/// `AT_FDCWD`), and never replaces anything: a taken name fails with
/// `EEXIST`. A file system that cannot promise that fails too, with
/// `EINVAL` or `ENOTSUP`. 0 when it was renamed, else -1 with `errno`.
package func renameToNewName(
    _ from: String, in fromFolder: Int32 = AT_FDCWD, to: String, under toFolder: Int32 = AT_FDCWD
) -> Int32 {
    #if canImport(Darwin)
    renameatx_np(fromFolder, from, toFolder, to, UInt32(RENAME_EXCL))
    #else
    rv_linux_rename_new(fromFolder, from, toFolder, to)
    #endif
}
