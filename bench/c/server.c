#define _GNU_SOURCE
#define _DARWIN_C_SOURCE
#define _POSIX_C_SOURCE 200809L

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <unistd.h>

#define MAX_CONNS 512
#define READ_CAP 16384
#define WRITE_CAP 16384

static const char PLAINTEXT_RESP[] =
    "HTTP/1.1 200 OK\r\n"
    "content-type: text/plain; charset=utf-8\r\n"
    "content-length: 13\r\n"
    "\r\n"
    "Hello, World!";

static const char NOT_FOUND_RESP[] =
    "HTTP/1.1 404 Not Found\r\n"
    "content-type: text/plain; charset=utf-8\r\n"
    "content-length: 10\r\n"
    "\r\n"
    "not found\n";

static const char PLAINTEXT_BODY[] = "Hello, World!";

struct conn {
    int fd;
    size_t rlen;
    size_t woff;
    size_t wlen;
    bool close_after;
    char rbuf[READ_CAP];
    char wbuf[WRITE_CAP];
};

struct worker_cfg {
    struct sockaddr_in addr;
};

static int set_nonblock(int fd) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) return -1;
    return fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

static int bind_listener(const struct sockaddr_in *addr) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
#ifdef SO_REUSEPORT
    (void)setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof(one));
#endif
#ifdef SO_NOSIGPIPE
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif

    if (set_nonblock(fd) < 0 ||
        bind(fd, (const struct sockaddr *)addr, sizeof(*addr)) < 0 ||
        listen(fd, 1024) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static ssize_t find_head_end(const char *buf, size_t len) {
    if (len < 4) return -1;
    const void *p = memmem(buf, len, "\r\n\r\n", 4);
    if (!p) return -1;
    return (const char *)p - buf + 4;
}

static size_t format_document_response(char *dst, size_t cap) {
    char body[64];
    int blen = snprintf(body, sizeof(body), "{\"message\":\"%s\"}", PLAINTEXT_BODY);
    int total = snprintf(
        dst,
        cap,
        "HTTP/1.1 200 OK\r\n"
        "content-type: application/json\r\n"
        "content-length: %d\r\n"
        "\r\n"
        "%.*s",
        blen,
        blen,
        body
    );
    return (size_t)total;
}

static bool drain_requests(struct conn *c) {
    while (c->rlen > 0) {
        ssize_t head_len = find_head_end(c->rbuf, c->rlen);
        if (head_len < 0) {
            return c->rlen < READ_CAP;
        }

        const char *req = c->rbuf;
        const char *sp1 = memchr(req, ' ', (size_t)head_len);
        if (!sp1) return false;
        const char *target = sp1 + 1;
        const char *sp2 = memchr(target, ' ', (size_t)(req + head_len - target));
        if (!sp2) return false;
        size_t target_len = (size_t)(sp2 - target);

        if (memmem(req, (size_t)head_len, "Connection: close", 17) ||
            memmem(req, (size_t)head_len, "connection: close", 17)) {
            c->close_after = true;
        }

        if (target_len == 10 && memcmp(target, "/plaintext", 10) == 0) {
            size_t n = sizeof(PLAINTEXT_RESP) - 1;
            if (c->wlen + n > WRITE_CAP) break;
            memcpy(c->wbuf + c->wlen, PLAINTEXT_RESP, n);
            c->wlen += n;
        } else if (target_len == 9 && memcmp(target, "/document", 9) == 0) {
            if (c->wlen + 256 > WRITE_CAP) break;
            c->wlen += format_document_response(c->wbuf + c->wlen, WRITE_CAP - c->wlen);
        } else {
            size_t n = sizeof(NOT_FOUND_RESP) - 1;
            if (c->wlen + n > WRITE_CAP) break;
            memcpy(c->wbuf + c->wlen, NOT_FOUND_RESP, n);
            c->wlen += n;
        }

        size_t remain = c->rlen - (size_t)head_len;
        if (remain > 0) {
            memmove(c->rbuf, c->rbuf + head_len, remain);
        }
        c->rlen = remain;
        if (c->close_after) break;
    }
    return true;
}

static bool flush_writes(struct conn *c) {
    while (c->woff < c->wlen) {
        ssize_t n = send(c->fd, c->wbuf + c->woff, c->wlen - c->woff, 0);
        if (n > 0) {
            c->woff += (size_t)n;
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            return true;
        }
        if (n < 0 && errno == EINTR) continue;
        return false;
    }
    c->woff = 0;
    c->wlen = 0;
    return true;
}

static void close_slot(struct pollfd *pfds, struct conn *conns, size_t idx, size_t *count) {
    close(conns[idx].fd);
    size_t last = *count - 1;
    if (idx != last) {
        conns[idx] = conns[last];
        pfds[idx + 1] = pfds[last + 1];
    }
    *count -= 1;
}

static void *worker_main(void *arg) {
    const struct worker_cfg *cfg = (const struct worker_cfg *)arg;
    int lfd = bind_listener(&cfg->addr);
    if (lfd < 0) return NULL;

    struct conn *conns = calloc(MAX_CONNS, sizeof(*conns));
    struct pollfd *pfds = calloc(MAX_CONNS + 1, sizeof(*pfds));
    if (!conns || !pfds) return NULL;

    pfds[0].fd = lfd;
    pfds[0].events = POLLIN;
    size_t count = 0;

    for (;;) {
        for (size_t i = 0; i < count; i++) {
            short ev = POLLIN;
            if (conns[i].woff < conns[i].wlen) ev |= POLLOUT;
            pfds[i + 1].fd = conns[i].fd;
            pfds[i + 1].events = ev;
            pfds[i + 1].revents = 0;
        }
        pfds[0].revents = 0;

        int ready = poll(pfds, (nfds_t)(count + 1), -1);
        if (ready < 0) {
            if (errno == EINTR) continue;
            break;
        }

        if (pfds[0].revents & POLLIN) {
            while (count < MAX_CONNS) {
                int cfd = accept(lfd, NULL, NULL);
                if (cfd < 0) break;
                int one = 1;
                (void)setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
                (void)setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
                if (set_nonblock(cfd) < 0) {
                    close(cfd);
                    continue;
                }
                memset(&conns[count], 0, sizeof(conns[count]));
                conns[count].fd = cfd;
                pfds[count + 1].fd = cfd;
                pfds[count + 1].events = POLLIN;
                pfds[count + 1].revents = 0;
                count += 1;
            }
        }

        size_t i = 0;
        while (i < count) {
            short rev = pfds[i + 1].revents;
            struct conn *c = &conns[i];
            bool dead = (rev & (POLLERR | POLLHUP | POLLNVAL)) != 0;

            if (!dead && (rev & POLLIN)) {
                while (c->rlen < READ_CAP) {
                    ssize_t n = recv(c->fd, c->rbuf + c->rlen, READ_CAP - c->rlen, 0);
                    if (n > 0) {
                        c->rlen += (size_t)n;
                        continue;
                    }
                    if (n == 0) {
                        dead = true;
                    } else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                        dead = true;
                    }
                    break;
                }
                if (!drain_requests(c)) dead = true;
            }

            if (c->woff < c->wlen) {
                if (!flush_writes(c)) dead = true;
            }

            if (c->close_after && c->woff == c->wlen) dead = true;

            if (dead) {
                close_slot(pfds, conns, i, &count);
                continue;
            }
            i += 1;
        }
    }

    close(lfd);
    free(pfds);
    free(conns);
    return NULL;
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);

    const char *address = "127.0.0.1";
    uint16_t port = 8083;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--address") == 0 && i + 1 < argc) {
            address = argv[++i];
        } else if (strcmp(argv[i], "--port") == 0 && i + 1 < argc) {
            port = (uint16_t)strtoul(argv[++i], NULL, 10);
        } else {
            fprintf(stderr, "unknown argument: %s\n", argv[i]);
            return 1;
        }
    }

    struct worker_cfg cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.addr.sin_family = AF_INET;
    cfg.addr.sin_port = htons(port);
    if (inet_pton(AF_INET, address, &cfg.addr.sin_addr) != 1) {
        fprintf(stderr, "bad address: %s\n", address);
        return 1;
    }

    long ncpu = sysconf(_SC_NPROCESSORS_ONLN);
    if (ncpu < 1) ncpu = 4;

    printf("c benchmark server on http://%s:%u/\n", address, (unsigned)port);
    fflush(stdout);

    for (long i = 1; i < ncpu; i++) {
        pthread_t th;
        if (pthread_create(&th, NULL, worker_main, &cfg) == 0) {
            pthread_detach(th);
        }
    }
    worker_main(&cfg);
    return 0;
}
