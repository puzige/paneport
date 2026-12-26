#include "IPC.h"
#include <libgen.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <stdlib.h>
#include <sys/event.h>
#include <sys/wait.h>

static int fail(const char *message) {
    fprintf(stderr, "Paneport Host: %s\n", message);
    return 1;
}

static bool validID(const char *s, unsigned long max) {
    if (*s < '1' || *s > '9' || strspn(s,"0123456789") != strlen(s)) return false;
    errno = 0;
    unsigned long value = strtoul(s, NULL, 10);
    return !errno && value <= max;
}

static int connectHost(void) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    if (!connect(fd, (const struct sockaddr *)&address, sizeof address) && sameUser(fd))
        return fd;
    close(fd);
    return -1;
}

// A static window may send nothing for a long time. Watch the SSH pipe for
// closure too, so disconnecting still releases the remote stream immediately.
static int relayStream(int fd) {
    int queue = kqueue();
    struct kevent watch[2], event;
    EV_SET(&watch[0], fd, EVFILT_READ, EV_ADD, 0, 0, NULL);
    EV_SET(&watch[1], STDOUT_FILENO, EVFILT_WRITE, EV_ADD|EV_CLEAR, 0, 0, NULL);
    if (queue < 0 || kevent(queue, watch, 2, NULL, 0, NULL) < 0)
        return fail("Cannot monitor the output pipe");
    char buf[65536];
    for (;;) {
        if (kevent(queue, NULL, 0, &event, 1, NULL) < 0) {
            if (errno == EINTR) continue;
            return fail("Cannot read stream");
        }
        if (event.ident == STDOUT_FILENO) {
            if (event.flags & (EV_EOF | EV_ERROR)) return 0;
            continue;
        }
        ssize_t n = read(fd, buf, sizeof buf);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return fail("Stream ended");
        if (!writeAll(STDOUT_FILENO, buf, n)) return errno == EPIPE ? 0 : fail("Output failed");
    }
}

int main(int argc, char **argv) {
    char cmd[64];
    bool video = !strcmp(basename(argv[0]), "stream");
    if (video) {
        if (argc != 3 || !validID(argv[1], UINT32_MAX) || !validID(argv[2], INT_MAX))
            return fail("Usage: stream WINDOW_ID PID");
        snprintf(cmd, sizeof cmd, "stream %s %s\n", argv[1], argv[2]);
    } else if (argc == 2 && (!strcmp(argv[1], "list") || !strcmp(argv[1], "permission"))) {
        snprintf(cmd, sizeof cmd, "%s\n", argv[1]);
    } else if (argc == 3 && !strcmp(argv[1], "frame") && validID(argv[2], UINT32_MAX)) {
        snprintf(cmd, sizeof cmd, "frame %s\n", argv[2]);
    } else {
        return fail("Usage: capture permission | list | frame WINDOW_ID");
    }

    char path[PATH_MAX], full[PATH_MAX];
    uint32_t size = sizeof path;
    if (_NSGetExecutablePath(path, &size) || !realpath(path, full) ||
        chdir(dirname(full)) || !privateDirectory()) return fail("Expected a private host directory");

    signal(SIGPIPE, SIG_IGN);
    int fd = connectHost();
    if (fd < 0) {
        pid_t child = fork();
        if (child == 0) {
            dup2(STDERR_FILENO, STDOUT_FILENO);
            execl("/usr/bin/open", "open", "-g", "./Paneport Host.app", NULL);
            _exit(1);
        }
        if (child > 0) waitpid(child, NULL, 0);
        for (int i = 0; i < 100 && fd < 0; i++) {
            usleep(50000);
            fd = connectHost();
        }
    }
    if (fd < 0) return fail("Open Paneport Host in the logged-in Mac session");

    struct timeval timeout = {25, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
    if (!writeAll(fd, cmd, strlen(cmd))) return fail("Cannot send request");
    char header[256];
    if (!readLine(fd, header, sizeof header)) return fail("No response");
    if (!strncmp(header, "ERR ", 4)) return fail(header+4);
    if (video && !strcmp(header, "OK stream")) return relayStream(fd);
    if (video || strncmp(header, "OK ", 3) || !validID(header+3, 128*1024*1024))
        return fail("Invalid response");

    size_t left = strtoul(header+3, NULL, 10);
    char buf[65536];
    while (left) {
        ssize_t n = read(fd, buf, left < sizeof buf ? left : sizeof buf);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return fail("Incomplete response");
        if (!writeAll(STDOUT_FILENO, buf, n)) return fail("Output failed");
        left -= n;
    }
    return 0;
}
