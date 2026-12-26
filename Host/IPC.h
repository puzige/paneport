#pragma once

#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

// Both sides change into the same owner-only folder before using a relative
// address. A full application support path can exceed sockaddr_un.sun_path.
static const struct sockaddr_un address = {
    .sun_family = AF_UNIX, .sun_path = "paneport.sock"
};

static inline bool privateDirectory(void) {
    struct stat st;
    return !stat(".", &st) && st.st_uid == getuid() && !(st.st_mode & 077);
}

static inline bool sameUser(int fd) {
    uid_t uid;
    gid_t gid;
    return !getpeereid(fd, &uid, &gid) && uid == getuid();
}

static inline bool readLine(int fd, char *line, size_t size) {
    size_t n = 0;
    while (n < size-1) {
        ssize_t k = read(fd, line+n, 1);
        if (k < 0 && errno == EINTR) continue;
        if (k != 1 || !line[n]) return false;
        if (line[n] == '\n') {
            line[n] = 0;
            return true;
        }
        n++;
    }
    return false;
}

static inline bool writeAll(int fd, const void *bytes, size_t size) {
    const uint8_t *p = bytes;
    while (size) {
        ssize_t k = write(fd, p, size);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) return false;
        p += k;
        size -= k;
    }
    return true;
}
