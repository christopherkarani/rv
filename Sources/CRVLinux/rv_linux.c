#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include "rv_linux.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

#include <linux/fs.h>

int rv_linux_pipe(int descriptors[2]) { return pipe2(descriptors, O_CLOEXEC); }

int rv_linux_accept(int listener, struct sockaddr *address, socklen_t *length) {
    return accept4(listener, address, length, SOCK_CLOEXEC);
}

int rv_linux_terminal_open(void) { return posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC); }

int rv_linux_terminal_grant(int main_end) { return grantpt(main_end); }

int rv_linux_terminal_unlock(int main_end) { return unlockpt(main_end); }

int rv_linux_terminal_name(int main_end, char *name, size_t size) { return ptsname_r(main_end, name, size); }

int rv_linux_rename_new(int from_folder, const char *from, int to_folder, const char *to) {
    return renameat2(from_folder, from, to_folder, to, RENAME_NOREPLACE);
}

int rv_linux_rename_swap(int left_folder, const char *left, int right_folder, const char *right) {
    return renameat2(left_folder, left, right_folder, right, RENAME_EXCHANGE);
}

int rv_linux_clone_file(int from, int to) { return ioctl(to, FICLONE, from); }

ssize_t rv_linux_copy_range(int from, int to, off_t offset, size_t count) {
    off_t in = offset, out = offset;
    return copy_file_range(from, &in, to, &out, count, 0);
}

off_t rv_linux_next_data(int file, off_t offset) { return lseek(file, offset, SEEK_DATA); }

off_t rv_linux_next_gap(int file, off_t offset) { return lseek(file, offset, SEEK_HOLE); }

int rv_linux_sync(int file) { return syncfs(file); }

int rv_linux_folds_case(int folder) {
    int flags = 0;
    if (ioctl(folder, FS_IOC_GETFLAGS, &flags) != 0) return -1;
    return (flags & FS_CASEFOLD_FL) != 0;
}

int rv_linux_process_open(pid_t process) {
    /* By number: glibc has the function from 2.36. */
    return (int)syscall(SYS_pidfd_open, process, 0u);
}

/* Newer than the headers of Ubuntu 22.04; the number of x86_64 and arm64. */
#ifndef SO_PEERPIDFD
#define SO_PEERPIDFD 77
#endif

int rv_linux_peer_process(int socket) {
    int process = -1;
    socklen_t size = sizeof process;
    return getsockopt(socket, SOL_SOCKET, SO_PEERPIDFD, &process, &size) == 0 ? process : -1;
}

int rv_linux_file_handle(int folder, const char *name) {
    return openat(folder, name, O_PATH | O_NOFOLLOW | O_CLOEXEC);
}

int rv_linux_mount_number(const char *path, uint64_t *number) {
    struct statx facts;
    if (statx(AT_FDCWD, path, AT_NO_AUTOMOUNT, STATX_MNT_ID, &facts) != 0) return errno;
    if ((facts.stx_mask & STATX_MNT_ID) == 0) return ENOTSUP;
    *number = facts.stx_mnt_id;
    return 0;
}

int rv_linux_created(const char *path, struct timespec *time) {
    struct statx facts;
    if (statx(AT_FDCWD, path, AT_NO_AUTOMOUNT, STATX_BTIME, &facts) != 0) return errno;
    if ((facts.stx_mask & STATX_BTIME) == 0) return ENOTSUP;
    time->tv_sec = facts.stx_btime.tv_sec;
    time->tv_nsec = facts.stx_btime.tv_nsec;
    return 0;
}

int rv_linux_spawn_close_from(posix_spawn_file_actions_t *actions, int lowest) {
    return posix_spawn_file_actions_addclosefrom_np(actions, lowest);
}

int rv_linux_spawn_change_folder(posix_spawn_file_actions_t *actions, const char *path) {
    return posix_spawn_file_actions_addchdir_np(actions, path);
}

short rv_linux_spawn_new_session(void) { return POSIX_SPAWN_SETSID; }
