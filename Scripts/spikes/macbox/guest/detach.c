/* guest/detach.c — run a command in its own session, so it outlives the
 * agent session that started it (spike S3: work that is running while the
 * VM is saved and restored). Redirect its output yourself. */
#include <fcntl.h>
#include <stdlib.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    pid_t child = fork();
    if (child < 0) return 1;
    if (child > 0) return 0;
    setsid();
    int null = open("/dev/null", O_RDWR);
    if (null >= 0) dup2(null, 0);
    execvp(argv[1], argv + 1);
    return 127;
}
