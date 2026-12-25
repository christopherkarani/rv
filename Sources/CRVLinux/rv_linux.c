#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include "rv_linux.h"

#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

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

int rv_linux_file_handle(int folder, const char *name) {
    return openat(folder, name, O_PATH | O_NOFOLLOW | O_CLOEXEC);
}

int rv_linux_spawn_close_from(posix_spawn_file_actions_t *actions, int lowest) {
    return posix_spawn_file_actions_addclosefrom_np(actions, lowest);
}

int rv_linux_spawn_change_folder(posix_spawn_file_actions_t *actions, const char *path) {
    return posix_spawn_file_actions_addchdir_np(actions, path);
}

short rv_linux_spawn_new_session(void) { return POSIX_SPAWN_SETSID; }
