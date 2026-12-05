#define _POSIX_C_SOURCE 200809L

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string_view>
#include <thread>
#include <vector>

namespace {

constexpr size_t kMaxConns = 512;
constexpr size_t kReadCap = 16384;
constexpr size_t kWriteCap = 65536;
constexpr int32_t kInitialWindow = 65535;

constexpr char kPreface[24] = {
    'P', 'R', 'I', ' ', '*', ' ', 'H', 'T', 'T', 'P', '/', '2',
    '.', '0', '\r', '\n', '\r', '\n', 'S', 'M', '\r', '\n', '\r', '\n',
};

constexpr char kPlaintext[] = "Hello, World!";
constexpr char kPathRaw[] = "/plaintext";
constexpr unsigned char kPathHuff[] = {0x62, 0xba, 0x06, 0x6a, 0x92, 0x5f, 0x29};

enum class Step { More, Ok, Dead };

struct Conn {
    int fd = -1;
    size_t rlen = 0;
    size_t woff = 0;
    size_t wlen = 0;
    size_t preface = 0;
    bool sent_settings = false;
    bool close_after = false;
    int32_t send_window = kInitialWindow;
    size_t pending_n = 0;
    std::array<uint32_t, 1024> pending{};
    std::array<char, kReadCap> rbuf{};
    std::array<char, kWriteCap> wbuf{};
};

int set_nonblock(int fd) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) return -1;
    return fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

int bind_listener(const sockaddr_in &addr) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
#ifdef SO_REUSEPORT
    setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof(one));
#endif
#ifdef SO_NOSIGPIPE
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif

    if (set_nonblock(fd) < 0 ||
        bind(fd, reinterpret_cast<const sockaddr *>(&addr), sizeof(addr)) < 0 ||
        listen(fd, 1024) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

void consume(Conn &c, size_t n) {
    size_t remain = c.rlen - n;
    if (remain > 0) {
        std::memmove(c.rbuf.data(), c.rbuf.data() + n, remain);
    }
    c.rlen = remain;
}

bool queue_frame(Conn &c, uint8_t type, uint8_t flags, uint32_t stream_id, const void *payload, size_t n) {
    if (c.wlen + 9 + n > kWriteCap) return false;
    unsigned char *p = reinterpret_cast<unsigned char *>(c.wbuf.data() + c.wlen);
    p[0] = static_cast<unsigned char>((n >> 16) & 0xff);
    p[1] = static_cast<unsigned char>((n >> 8) & 0xff);
    p[2] = static_cast<unsigned char>(n & 0xff);
    p[3] = type;
    p[4] = flags;
    uint32_t id = stream_id & 0x7fffffffu;
    p[5] = static_cast<unsigned char>((id >> 24) & 0xff);
    p[6] = static_cast<unsigned char>((id >> 16) & 0xff);
    p[7] = static_cast<unsigned char>((id >> 8) & 0xff);
    p[8] = static_cast<unsigned char>(id & 0xff);
    if (n > 0) std::memcpy(p + 9, payload, n);
    c.wlen += 9 + n;
    return true;
}

bool queue_plaintext(Conn &c, uint32_t stream_id) {
    if (c.wlen + 32 > kWriteCap) return false;
    const unsigned char status = 0x88;
    if (!queue_frame(c, 0x1, 0x4, stream_id, &status, 1)) return false;
    if (!queue_frame(c, 0x0, 0x1, stream_id, kPlaintext, sizeof(kPlaintext) - 1)) return false;
    return true;
}

bool path_is_plaintext(const char *payload, size_t n) {
    std::string_view bytes(payload, n);
    if (bytes.find(std::string_view(kPathRaw, sizeof(kPathRaw) - 1)) != std::string_view::npos) return true;
    return bytes.find(std::string_view(reinterpret_cast<const char *>(kPathHuff), sizeof(kPathHuff))) != std::string_view::npos;
}

void drain_pending(Conn &c) {
    size_t sent = 0;
    while (sent < c.pending_n && c.send_window >= 13) {
        if (!queue_plaintext(c, c.pending[sent])) break;
        c.send_window -= 13;
        sent += 1;
    }
    if (sent == 0) return;
    size_t remain = c.pending_n - sent;
    if (remain > 0) {
        std::memmove(c.pending.data(), c.pending.data() + sent, remain * sizeof(uint32_t));
    }
    c.pending_n = remain;
}

bool add_window(Conn &c, uint32_t inc) {
    if (inc == 0 || inc > 0x7fffffffu) return false;
    int64_t sum = static_cast<int64_t>(c.send_window) + inc;
    if (sum > 0x7fffffff) return false;
    c.send_window = static_cast<int32_t>(sum);
    drain_pending(c);
    return true;
}

Step on_frame(Conn &c, uint8_t type, uint8_t flags, uint32_t stream_id, const char *payload, size_t len) {
    if (type == 0x4) {
        if ((flags & 0x1) == 0) {
            if (!queue_frame(c, 0x4, 0x1, 0, nullptr, 0)) return Step::More;
        }
        consume(c, 9 + len);
        return Step::Ok;
    }
    if (type == 0x8) {
        if (len != 4) return Step::Dead;
        const auto *b = reinterpret_cast<const unsigned char *>(payload);
        uint32_t inc = (static_cast<uint32_t>(b[0]) << 24) | (static_cast<uint32_t>(b[1]) << 16) |
                       (static_cast<uint32_t>(b[2]) << 8) | b[3];
        inc &= 0x7fffffffu;
        if (!add_window(c, inc)) return Step::Dead;
        consume(c, 9 + len);
        return Step::Ok;
    }
    if (type == 0x6) {
        if (len != 8) return Step::Dead;
        if ((flags & 0x1) == 0) {
            if (!queue_frame(c, 0x6, 0x1, 0, payload, 8)) return Step::More;
        }
        consume(c, 9 + len);
        return Step::Ok;
    }
    if (type == 0x7) {
        c.close_after = true;
        consume(c, 9 + len);
        return Step::Ok;
    }
    if (type == 0x1 && path_is_plaintext(payload, len)) {
        if (c.send_window < 13) {
            if (c.pending_n == c.pending.size()) return Step::More;
            c.pending[c.pending_n++] = stream_id;
        } else if (!queue_plaintext(c, stream_id)) {
            return Step::More;
        } else {
            c.send_window -= 13;
        }
        consume(c, 9 + len);
        return Step::Ok;
    }
    consume(c, 9 + len);
    return Step::Ok;
}

bool pump(Conn &c) {
    for (;;) {
        if (c.preface < sizeof(kPreface)) {
            size_t need = sizeof(kPreface) - c.preface;
            size_t n = std::min(c.rlen, need);
            if (n == 0) return true;
            if (std::memcmp(c.rbuf.data(), kPreface + c.preface, n) != 0) return false;
            c.preface += n;
            consume(c, n);
            if (c.preface < sizeof(kPreface)) return true;
            continue;
        }
        if (!c.sent_settings) {
            if (!queue_frame(c, 0x4, 0, 0, nullptr, 0)) return true;
            c.sent_settings = true;
        }
        drain_pending(c);
        if (c.rlen < 9) return true;
        const auto *b = reinterpret_cast<const unsigned char *>(c.rbuf.data());
        size_t len = (static_cast<size_t>(b[0]) << 16) | (static_cast<size_t>(b[1]) << 8) | b[2];
        if (len > 16384) return false;
        if (c.rlen < 9 + len) return true;
        uint32_t stream_id = (static_cast<uint32_t>(b[5]) << 24) | (static_cast<uint32_t>(b[6]) << 16) |
                             (static_cast<uint32_t>(b[7]) << 8) | b[8];
        stream_id &= 0x7fffffffu;
        Step step = on_frame(c, b[3], b[4], stream_id, c.rbuf.data() + 9, len);
        if (step == Step::More) return true;
        if (step == Step::Dead) return false;
    }
}

bool flush_writes(Conn &c) {
    while (c.woff < c.wlen) {
        ssize_t n = send(c.fd, c.wbuf.data() + c.woff, c.wlen - c.woff, 0);
        if (n > 0) {
            c.woff += static_cast<size_t>(n);
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return true;
        if (n < 0 && errno == EINTR) continue;
        return false;
    }
    c.woff = 0;
    c.wlen = 0;
    return true;
}

void run_worker(sockaddr_in addr) {
    int lfd = bind_listener(addr);
    if (lfd < 0) return;

    std::vector<Conn> conns(kMaxConns);
    std::vector<pollfd> pfds(kMaxConns + 1);
    pfds[0] = pollfd{lfd, POLLIN, 0};
    size_t count = 0;

    for (;;) {
        for (size_t i = 0; i < count; i++) {
            short ev = POLLIN;
            if (conns[i].woff < conns[i].wlen) ev |= POLLOUT;
            pfds[i + 1] = pollfd{conns[i].fd, ev, 0};
        }
        pfds[0].revents = 0;

        int ready = poll(pfds.data(), static_cast<nfds_t>(count + 1), -1);
        if (ready < 0) {
            if (errno == EINTR) continue;
            break;
        }

        if (pfds[0].revents & POLLIN) {
            while (count < kMaxConns) {
                int cfd = accept(lfd, nullptr, nullptr);
                if (cfd < 0) break;
                int one = 1;
                setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
                setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
                if (set_nonblock(cfd) < 0) {
                    close(cfd);
                    continue;
                }
                conns[count] = Conn{};
                conns[count].fd = cfd;
                count += 1;
            }
        }

        size_t i = 0;
        while (i < count) {
            short rev = pfds[i + 1].revents;
            Conn &c = conns[i];
            bool dead = (rev & POLLNVAL) != 0;

            if (!dead && (rev & POLLIN)) {
                while (c.rlen < kReadCap && c.wlen < kWriteCap / 2) {
                    ssize_t n = recv(c.fd, c.rbuf.data() + c.rlen, kReadCap - c.rlen, 0);
                    if (n > 0) {
                        c.rlen += static_cast<size_t>(n);
                    } else if (n == 0) {
                        dead = true;
                        break;
                    } else if (errno == EINTR) {
                        continue;
                    } else {
                        if (errno != EAGAIN && errno != EWOULDBLOCK) dead = true;
                        break;
                    }
                    if (!pump(c) || !flush_writes(c)) {
                        dead = true;
                        break;
                    }
                }
            }
            if (!dead && (rev & POLLHUP) && (rev & POLLIN) == 0) {
                ssize_t n = recv(c.fd, c.rbuf.data() + c.rlen, kReadCap - c.rlen, 0);
                if (n > 0) {
                    c.rlen += static_cast<size_t>(n);
                } else if (n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
                    dead = true;
                }
            }
            if (!dead && (rev & POLLERR)) dead = true;

            if (!dead && c.rlen > 0 && !pump(c)) dead = true;
            if (!dead && c.woff < c.wlen && !flush_writes(c)) dead = true;
            if (!dead && c.rlen > 0 && c.woff == c.wlen) {
                if (!pump(c)) dead = true;
                if (!dead && c.woff < c.wlen && !flush_writes(c)) dead = true;
            }

            if (c.close_after && c.woff == c.wlen) dead = true;

            if (dead) {
                close(c.fd);
                size_t last = count - 1;
                if (i != last) {
                    conns[i] = conns[last];
                }
                count -= 1;
                continue;
            }
            i += 1;
        }
    }

    close(lfd);
}

}  // namespace

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);

    const char *address = "127.0.0.1";
    uint16_t port = 8086;

    for (int i = 1; i < argc; i++) {
        if (std::strcmp(argv[i], "--address") == 0 && i + 1 < argc) {
            address = argv[++i];
        } else if (std::strcmp(argv[i], "--port") == 0 && i + 1 < argc) {
            port = static_cast<uint16_t>(std::strtoul(argv[++i], nullptr, 10));
        } else {
            std::fprintf(stderr, "unknown argument: %s\n", argv[i]);
            return 1;
        }
    }

    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    if (inet_pton(AF_INET, address, &addr.sin_addr) != 1) {
        std::fprintf(stderr, "bad address: %s\n", address);
        return 1;
    }

    unsigned ncpu = std::max(1u, std::thread::hardware_concurrency());

    std::printf("c++ http2 benchmark server on http://%s:%u/\n", address, static_cast<unsigned>(port));
    std::fflush(stdout);

    std::vector<std::thread> workers;
    for (unsigned i = 1; i < ncpu; i++) {
        workers.emplace_back(run_worker, addr);
    }
    run_worker(addr);
    for (auto &w : workers) w.join();
    return 0;
}
