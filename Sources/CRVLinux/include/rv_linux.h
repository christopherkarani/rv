/*
 * Linux calls that Swift's Glibc module does not have everywhere rv builds.
 * glibc declares them under _GNU_SOURCE, and the module of Ubuntu 22.04
 * (where releases are built, glibc 2.35) leaves them out. Each function here
 * is the one call it names, with the flags rv always wants. All return what
 * the call does: below 0 (or an error number, for the spawn actions) means
 * that it did not happen.
 */
#ifndef RV_LINUX_H
#define RV_LINUX_H

#include <spawn.h>
#include <stddef.h>
#include <stdint.h>
/* For Swift, whose Glibc module has no epoll. */
#include <sys/epoll.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <time.h>

/* pipe2 and accept4, close-on-exec from the start: a process that another
 * thread spawns meanwhile cannot get the descriptors. */
int rv_linux_pipe(int descriptors[2]);
int rv_linux_accept(int listener, struct sockaddr *address, socklen_t *length);

/* A pseudo-terminal: the main end, close-on-exec and nobody's controlling
 * terminal, then the steps before its other end can be opened by name. */
int rv_linux_terminal_open(void);
int rv_linux_terminal_grant(int main_end);
int rv_linux_terminal_unlock(int main_end);
/* Writes the other end's path, NUL included. An error number, 0 on success. */
int rv_linux_terminal_name(int main_end, char *name, size_t size);

/* renameat2 that fails with EEXIST rather than replace anything. EINVAL on a
 * file system that cannot promise that. */
int rv_linux_rename_new(int from_folder, const char *from, int to_folder, const char *to);

/* renameat2 that swaps two names in one step: neither is ever missing. EINVAL
 * on a file system that cannot do that. */
int rv_linux_rename_swap(int left_folder, const char *left, int right_folder, const char *right);

/* Makes `to` share the blocks of `from` until one of them is written
 * (FICLONE). EXDEV or ENOTSUP where the file system cannot. */
int rv_linux_clone_file(int from, int to);

/* Copies up to `count` bytes at `offset` of `from` to the same offset of
 * `to`, inside the kernel. How many were copied; 0 at the end. EXDEV, EINVAL
 * or ENOSYS where the kernel cannot do it for these two files. */
ssize_t rv_linux_copy_range(int from, int to, off_t offset, size_t count);

/* Where written bytes start at or after `offset`, and where the gap after
 * them starts. Below 0 with ENXIO when nothing but a gap is left. */
off_t rv_linux_next_data(int file, off_t offset);
off_t rv_linux_next_gap(int file, off_t offset);

/* Writes the file system that holds `file` out to its disk. */
int rv_linux_sync(int file);

/* 1 when names in `folder` that differ only by case are one name, 0 when
 * not, below 0 when the file system does not say. */
int rv_linux_folds_case(int folder);

/* A descriptor for one process, close-on-exec: it becomes readable when the
 * process ends, and stays that process's when the pid is used again. */
int rv_linux_process_open(pid_t process);

/* The same for the process that connected the other end of a Unix socket, or
 * began to listen on it: that very process, whoever has its pid by now.
 * ENOPROTOOPT before Linux 6.5. */
int rv_linux_peer_process(int socket);

/* A handle on the file or folder `name` in `folder` itself, without opening
 * it (O_PATH): never what a link leads to, and nothing a pipe or a device
 * can hold up. fstat takes it. */
int rv_linux_file_handle(int folder, const char *name);

/* The number of the mount that holds `path`, as /proc/self/mountinfo gives
 * it. An error number, 0 on success; ENOTSUP before Linux 5.8. */
int rv_linux_mount_number(const char *path, uint64_t *number);

/* When what `path` names was made. An error number, 0 on success; ENOTSUP
 * from a file system that keeps no such time. */
int rv_linux_created(const char *path, struct timespec *time);

/* posix_spawn file actions. An error number, 0 on success. */
int rv_linux_spawn_close_from(posix_spawn_file_actions_t *actions, int lowest);
int rv_linux_spawn_change_folder(posix_spawn_file_actions_t *actions, const char *path);

/* The spawn flag that starts a session. */
short rv_linux_spawn_new_session(void);

#endif
