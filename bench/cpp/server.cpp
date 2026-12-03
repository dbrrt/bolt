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
constexpr size_t kWriteCap = 16384;

constexpr std::string_view kPlaintextBody = "Hello, World!";

constexpr std::string_view kPlaintextResp =
    "HTTP/1.1 200 OK\r\n"
    "content-type: text/plain; charset=utf-8\r\n"
    "content-length: 13\r\n"
    "\r\n"
    "Hello, World!";

constexpr std::string_view kNotFoundResp =
    "HTTP/1.1 404 Not Found\r\n"
    "content-type: text/plain; charset=utf-8\r\n"
    "content-length: 10\r\n"
    "\r\n"
    "not found\n";

struct Conn {
    int fd = -1;
    size_t rlen = 0;
    size_t woff = 0;
    size_t wlen = 0;
    bool close_after = false;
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

size_t format_document_response(char *dst, size_t cap) {
    char body[64];
    int blen = std::snprintf(
        body,
        sizeof(body),
        "{\"message\":\"%.*s\"}",
        static_cast<int>(kPlaintextBody.size()),
        kPlaintextBody.data()
    );
    int total = std::snprintf(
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
    return static_cast<size_t>(total);
}

bool drain_requests(Conn &c) {
    while (c.rlen > 0) {
        std::string_view view(c.rbuf.data(), c.rlen);
        size_t end = view.find("\r\n\r\n");
        if (end == std::string_view::npos) {
            return c.rlen < kReadCap;
        }
        size_t head_len = end + 4;
        std::string_view head = view.substr(0, head_len);

        size_t sp1 = head.find(' ');
        if (sp1 == std::string_view::npos) return false;
        size_t sp2 = head.find(' ', sp1 + 1);
        if (sp2 == std::string_view::npos) return false;
        std::string_view target = head.substr(sp1 + 1, sp2 - (sp1 + 1));

        if (head.find("Connection: close") != std::string_view::npos ||
            head.find("connection: close") != std::string_view::npos) {
            c.close_after = true;
        }

        if (target == "/plaintext") {
            if (c.wlen + kPlaintextResp.size() > kWriteCap) break;
            std::memcpy(c.wbuf.data() + c.wlen, kPlaintextResp.data(), kPlaintextResp.size());
            c.wlen += kPlaintextResp.size();
        } else if (target == "/document") {
            if (c.wlen + 256 > kWriteCap) break;
            c.wlen += format_document_response(c.wbuf.data() + c.wlen, kWriteCap - c.wlen);
        } else {
            if (c.wlen + kNotFoundResp.size() > kWriteCap) break;
            std::memcpy(c.wbuf.data() + c.wlen, kNotFoundResp.data(), kNotFoundResp.size());
            c.wlen += kNotFoundResp.size();
        }

        size_t remain = c.rlen - head_len;
        if (remain > 0) {
            std::memmove(c.rbuf.data(), c.rbuf.data() + head_len, remain);
        }
        c.rlen = remain;
        if (c.close_after) break;
    }
    return true;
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
                pfds[count + 1] = pollfd{cfd, POLLIN, 0};
                count += 1;
            }
        }

        size_t i = 0;
        while (i < count) {
            short rev = pfds[i + 1].revents;
            Conn &c = conns[i];
            bool dead = (rev & (POLLERR | POLLHUP | POLLNVAL)) != 0;

            if (!dead && (rev & POLLIN)) {
                while (c.rlen < kReadCap) {
                    ssize_t n = recv(c.fd, c.rbuf.data() + c.rlen, kReadCap - c.rlen, 0);
                    if (n > 0) {
                        c.rlen += static_cast<size_t>(n);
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

            if (c.woff < c.wlen) {
                if (!flush_writes(c)) dead = true;
            }

            if (c.close_after && c.woff == c.wlen) dead = true;

            if (dead) {
                close(c.fd);
                size_t last = count - 1;
                if (i != last) {
                    conns[i] = conns[last];
                    pfds[i + 1] = pfds[last + 1];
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
    uint16_t port = 8084;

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

    std::printf("c++ benchmark server on http://%s:%u/\n", address, static_cast<unsigned>(port));
    std::fflush(stdout);

    std::vector<std::thread> workers;
    for (unsigned i = 1; i < ncpu; i++) {
        workers.emplace_back(run_worker, addr);
    }
    run_worker(addr);
    for (auto &w : workers) w.join();
    return 0;
}
