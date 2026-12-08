/*
 * What the agent cage's tests run inside it (agent_cage_test.sh). One
 * operation per run; the exit status is 0 when it worked and the errno
 * when it did not, so the test reads the kernel's (or the connector's)
 * answer directly.
 *
 *   write PATH          create PATH
 *   read PATH           open PATH for reading
 *   connect PORT        TCP connect to 127.0.0.1:PORT
 *   connect6 PORT       TCP connect to [::1]:PORT
 *   serve ADDRESS       bind ADDRESS:0 (IPv4), listen, connect to the
 *                       port it got, accept, pass one byte; exit 0 when
 *                       the byte arrived and the bound address is loopback
 *   serve6              the same on [::]:0 over IPv6
 *   bind ADDRESS        bind ADDRESS:0 (IPv4) only
 *   listen-unbound      listen on a socket never bound
 *   reuseport           set SO_REUSEPORT
 *   udp                 make a UDP socket
 *   pty                 open a new terminal pair and read its settings
 *   unix-serve PATH     listen on a Unix socket at PATH, connect to it,
 *                       accept, pass one byte
 *   unix-connect PATH   connect to the Unix socket at PATH
 *   unix-outside PATH   (not caged) listen on a Unix socket at PATH, accept
 *                       forever
 *   outside PORTFILE    (not caged) listen on 127.0.0.1:0, write the port
 *                       to PORTFILE, accept forever
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <termios.h>
#include <unistd.h>

static int fail(void) { return errno == 0 ? 255 : errno; }

static int connect_to(int family, const char *port_text) {
    int sock = socket(family, SOCK_STREAM, 0);
    if (sock < 0) return fail();
    if (family == AF_INET) {
        struct sockaddr_in to = { .sin_family = AF_INET, .sin_port = htons((unsigned short)atoi(port_text)) };
        to.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (connect(sock, (struct sockaddr *)&to, sizeof(to)) != 0) return fail();
    } else {
        struct sockaddr_in6 to = { .sin6_family = AF_INET6, .sin6_port = htons((unsigned short)atoi(port_text)) };
        to.sin6_addr = in6addr_loopback;
        if (connect(sock, (struct sockaddr *)&to, sizeof(to)) != 0) return fail();
    }
    return 0;
}

static int serve(int family, const char *address) {
    struct sockaddr_storage bound;
    socklen_t size = sizeof(bound);
    int server = socket(family, SOCK_STREAM, 0);
    int client;
    int accepted;
    char byte = 0;
    unsigned short port;
    int loopback;

    if (server < 0) return fail();
    if (family == AF_INET) {
        struct sockaddr_in at = { .sin_family = AF_INET };
        inet_pton(AF_INET, address, &at.sin_addr);
        if (bind(server, (struct sockaddr *)&at, sizeof(at)) != 0) return fail();
    } else {
        struct sockaddr_in6 at = { .sin6_family = AF_INET6 };
        at.sin6_addr = in6addr_any;
        if (bind(server, (struct sockaddr *)&at, sizeof(at)) != 0) return fail();
    }
    if (listen(server, 4) != 0) return fail();
    if (getsockname(server, (struct sockaddr *)&bound, &size) != 0) return fail();
    if (family == AF_INET) {
        struct sockaddr_in *at = (struct sockaddr_in *)&bound;
        port = ntohs(at->sin_port);
        loopback = (ntohl(at->sin_addr.s_addr) >> 24) == 127;
    } else {
        struct sockaddr_in6 *at = (struct sockaddr_in6 *)&bound;
        port = ntohs(at->sin6_port);
        loopback = IN6_IS_ADDR_LOOPBACK(&at->sin6_addr);
    }
    if (!loopback) return 200;
    client = socket(family, SOCK_STREAM, 0);
    if (client < 0) return fail();
    if (family == AF_INET) {
        struct sockaddr_in to = { .sin_family = AF_INET, .sin_port = htons(port) };
        to.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (connect(client, (struct sockaddr *)&to, sizeof(to)) != 0) return fail();
    } else {
        struct sockaddr_in6 to = { .sin6_family = AF_INET6, .sin6_port = htons(port) };
        to.sin6_addr = in6addr_loopback;
        if (connect(client, (struct sockaddr *)&to, sizeof(to)) != 0) return fail();
    }
    accepted = accept(server, NULL, NULL);
    if (accepted < 0) return fail();
    if (write(client, "x", 1) != 1 || read(accepted, &byte, 1) != 1) return fail();
    return byte == 'x' ? 0 : 201;
}

static struct sockaddr_un unix_address(const char *path) {
    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    strncpy(address.sun_path, path, sizeof(address.sun_path) - 1);
    return address;
}

int main(int argc, char **argv) {
    const char *op = argc > 1 ? argv[1] : "";
    const char *arg = argc > 2 ? argv[2] : "";
    errno = 0;
    if (strcmp(op, "write") == 0) {
        int fd = open(arg, O_WRONLY | O_CREAT | O_TRUNC, 0600);
        return fd < 0 ? fail() : 0;
    }
    if (strcmp(op, "read") == 0) {
        int fd = open(arg, O_RDONLY);
        return fd < 0 ? fail() : 0;
    }
    if (strcmp(op, "connect") == 0) return connect_to(AF_INET, arg);
    if (strcmp(op, "connect6") == 0) return connect_to(AF_INET6, arg);
    if (strcmp(op, "serve") == 0) return serve(AF_INET, arg);
    if (strcmp(op, "serve6") == 0) return serve(AF_INET6, "::");
    if (strcmp(op, "bind") == 0) {
        struct sockaddr_in at = { .sin_family = AF_INET };
        int sock = socket(AF_INET, SOCK_STREAM, 0);
        if (sock < 0) return fail();
        inet_pton(AF_INET, arg, &at.sin_addr);
        return bind(sock, (struct sockaddr *)&at, sizeof(at)) == 0 ? 0 : fail();
    }
    if (strcmp(op, "listen-unbound") == 0) {
        int sock = socket(AF_INET, SOCK_STREAM, 0);
        if (sock < 0) return fail();
        return listen(sock, 1) == 0 ? 0 : fail();
    }
    if (strcmp(op, "reuseport") == 0) {
        int on = 1;
        int sock = socket(AF_INET, SOCK_STREAM, 0);
        if (sock < 0) return fail();
        return setsockopt(sock, SOL_SOCKET, SO_REUSEPORT, &on, sizeof(on)) == 0 ? 0 : fail();
    }
    if (strcmp(op, "udp") == 0) {
        return socket(AF_INET, SOCK_DGRAM, 0) < 0 ? fail() : 0;
    }
    if (strcmp(op, "pty") == 0) {
        struct termios settings;
        int master = posix_openpt(O_RDWR | O_NOCTTY);
        int slave;
        if (master < 0 || grantpt(master) != 0 || unlockpt(master) != 0) return fail();
        slave = open(ptsname(master), O_RDWR | O_NOCTTY);
        if (slave < 0) return fail();
        return tcgetattr(slave, &settings) == 0 ? 0 : fail();
    }
    if (strcmp(op, "unix-serve") == 0 || strcmp(op, "unix-outside") == 0) {
        struct sockaddr_un address = unix_address(arg);
        int server = socket(AF_UNIX, SOCK_STREAM, 0);
        int client;
        int accepted;
        char byte = 0;
        if (server < 0) return fail();
        if (bind(server, (struct sockaddr *)&address, sizeof(address)) != 0) return fail();
        if (listen(server, 4) != 0) return fail();
        if (strcmp(op, "unix-outside") == 0) {
            for (;;) {
                accepted = accept(server, NULL, NULL);
                if (accepted >= 0) close(accepted);
            }
        }
        client = socket(AF_UNIX, SOCK_STREAM, 0);
        if (client < 0) return fail();
        if (connect(client, (struct sockaddr *)&address, sizeof(address)) != 0) return fail();
        accepted = accept(server, NULL, NULL);
        if (accepted < 0) return fail();
        if (write(client, "x", 1) != 1 || read(accepted, &byte, 1) != 1) return fail();
        return byte == 'x' ? 0 : 201;
    }
    if (strcmp(op, "unix-connect") == 0) {
        struct sockaddr_un address = unix_address(arg);
        int sock = socket(AF_UNIX, SOCK_STREAM, 0);
        if (sock < 0) return fail();
        return connect(sock, (struct sockaddr *)&address, sizeof(address)) == 0 ? 0 : fail();
    }
    if (strcmp(op, "outside") == 0) {
        struct sockaddr_in at = { .sin_family = AF_INET };
        socklen_t size = sizeof(at);
        int server = socket(AF_INET, SOCK_STREAM, 0);
        FILE *out;
        at.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (server < 0 || bind(server, (struct sockaddr *)&at, sizeof(at)) != 0 || listen(server, 16) != 0
            || getsockname(server, (struct sockaddr *)&at, &size) != 0) return fail();
        out = fopen(arg, "w");
        if (out == NULL) return fail();
        fprintf(out, "%d\n", ntohs(at.sin_port));
        fclose(out);
        for (;;) {
            int accepted = accept(server, NULL, NULL);
            if (accepted >= 0) close(accepted);
        }
    }
    return 254;
}
