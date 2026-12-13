// Event-driven kqueue (macOS) / epoll (Linux) HTTP/1.1 Keep-Alive Load Generator (wrk-style)
// Eliminates 128/256-client-thread OS scheduler contention to expose true multi-core server saturation.
// Usage: ./bench_http_kqueue <port> <path> <threads> <total_conns> <duration_sec>
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#if defined(__APPLE__) || defined(__FreeBSD__)
#include <sys/event.h>
#define USE_KQUEUE 1
#elif defined(__linux__)
#include <sys/epoll.h>
#define USE_EPOLL 1
#endif
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

typedef struct {
    int fd;
    size_t used;
    size_t hdr_end;
    long cl;
    uint64_t t0_ns;
    char buf[16384];
} Conn;

typedef struct {
    int port;
    const char *req;
    size_t req_len;
    int nconns;
    int dur_sec;
    uint64_t requests;
    uint64_t errors;
    uint64_t *lat_us;
    size_t lat_cap;
    size_t lat_len;
} ThreadArg;

static inline uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static int connect_nonblock(int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    return fd;
}

static int send_req(Conn *c, const char *req, size_t len) {
    c->used = 0;
    c->hdr_end = 0;
    c->cl = -1;
    c->t0_ns = now_ns();
    ssize_t n = send(c->fd, req, len, 0);
    return (n == (ssize_t)len) ? 1 : 0;
}

static void *kq_thread(void *p) {
    ThreadArg *arg = (ThreadArg *)p;
    Conn *conns = calloc((size_t)arg->nconns, sizeof(Conn));
#ifdef USE_KQUEUE
    int evfd = kqueue();
    if (evfd < 0) { free(conns); return NULL; }
    struct kevent *evs = malloc(sizeof(struct kevent) * (size_t)arg->nconns);
#else
    int evfd = epoll_create1(EPOLL_CLOEXEC);
    if (evfd < 0) { free(conns); return NULL; }
    struct epoll_event *evs = malloc(sizeof(struct epoll_event) * (size_t)arg->nconns);
#endif

    for (int i = 0; i < arg->nconns; i++) {
        conns[i].fd = connect_nonblock(arg->port);
        if (conns[i].fd < 0) { arg->errors++; continue; }
#ifdef USE_KQUEUE
        struct kevent kev;
        EV_SET(&kev, (uintptr_t)conns[i].fd, EVFILT_READ, EV_ADD | EV_ENABLE, 0, 0, &conns[i]);
        kevent(evfd, &kev, 1, NULL, 0, NULL);
#else
        struct epoll_event ev;
        memset(&ev, 0, sizeof(ev));
        ev.events = EPOLLIN;
        ev.data.ptr = &conns[i];
        epoll_ctl(evfd, EPOLL_CTL_ADD, conns[i].fd, &ev);
#endif
        if (!send_req(&conns[i], arg->req, arg->req_len)) {
            arg->errors++;
            close(conns[i].fd);
            conns[i].fd = -1;
        }
    }

    uint64_t end_ns = now_ns() + (uint64_t)arg->dur_sec * 1000000000ULL;
#ifdef USE_KQUEUE
    struct timespec ts = { 0, 50000000L }; /* 50ms */
#endif

    while (now_ns() < end_ns) {
#ifdef USE_KQUEUE
        int n = kevent(evfd, NULL, 0, evs, arg->nconns, &ts);
#else
        int n = epoll_wait(evfd, evs, arg->nconns, 50);
#endif
        if (n <= 0) continue;
        for (int i = 0; i < n; i++) {
#ifdef USE_KQUEUE
            Conn *c = (Conn *)evs[i].udata;
#else
            Conn *c = (Conn *)evs[i].data.ptr;
#endif
            if (!c || c->fd < 0) continue;
            ssize_t r = recv(c->fd, c->buf + c->used, sizeof(c->buf) - 1 - c->used, 0);
            if (r <= 0) {
                if (r < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) continue;
                arg->errors++;
                close(c->fd);
                c->fd = -1;
                continue;
            }
            c->used += (size_t)r;
            if (c->hdr_end == 0 && c->used >= 4) {
                for (size_t j = 0; j + 3 < c->used; j++) {
                    if (c->buf[j] == '\r' && c->buf[j+1] == '\n' && c->buf[j+2] == '\r' && c->buf[j+3] == '\n') {
                        c->hdr_end = j + 4;
                        c->buf[j] = '\0';
                        char *clp = strcasestr(c->buf, "Content-Length:");
                        c->cl = clp ? strtol(clp + 15, NULL, 10) : 0;
                        c->buf[j] = '\r';
                        break;
                    }
                }
            }
            if (c->hdr_end > 0 && c->cl >= 0 && c->used >= c->hdr_end + (size_t)c->cl) {
                uint64_t dt_us = (now_ns() - c->t0_ns) / 1000;
                if (c->hdr_end >= 12 && c->buf[9] == '2') {
                    arg->requests++;
                    if (arg->lat_len < arg->lat_cap) arg->lat_us[arg->lat_len++] = dt_us;
                } else {
                    arg->errors++;
                }
                if (now_ns() < end_ns) {
                    if (!send_req(c, arg->req, arg->req_len)) {
                        arg->errors++;
                        close(c->fd);
                        c->fd = -1;
                    }
                }
            }
        }
    }

    for (int i = 0; i < arg->nconns; i++) {
        if (conns[i].fd >= 0) close(conns[i].fd);
    }
    free(evs);
    free(conns);
    close(evfd);
    return NULL;
}

static int cmp_u64(const void *a, const void *b) {
    uint64_t va = *(const uint64_t *)a, vb = *(const uint64_t *)b;
    return (va > vb) - (va < vb);
}

int main(int argc, char **argv) {
    if (argc < 6) {
        fprintf(stderr, "Usage: %s <port> <path> <threads> <total_conns> <duration_sec>\n", argv[0]);
        return 2;
    }
    int port = atoi(argv[1]);
    const char *path = argv[2];
    int nthreads = atoi(argv[3]);
    int total_conns = atoi(argv[4]);
    int dur = atoi(argv[5]);
    if (nthreads < 1) nthreads = 1;
    if (total_conns < nthreads) total_conns = nthreads;

    char req[512];
    int rlen = snprintf(req, sizeof(req),
        "GET %s HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: keep-alive\r\n\r\n", path);

    pthread_t *ths = calloc((size_t)nthreads, sizeof(pthread_t));
    ThreadArg *args = calloc((size_t)nthreads, sizeof(ThreadArg));
    for (int i = 0; i < nthreads; i++) {
        args[i].port = port;
        args[i].req = req;
        args[i].req_len = (size_t)rlen;
        args[i].nconns = total_conns / nthreads + (i < (total_conns % nthreads) ? 1 : 0);
        args[i].dur_sec = dur;
        args[i].lat_cap = 200000;
        args[i].lat_us = malloc(args[i].lat_cap * sizeof(uint64_t));
    }

    uint64_t t0 = now_ns();
    for (int i = 0; i < nthreads; i++) pthread_create(&ths[i], NULL, kq_thread, &args[i]);
    for (int i = 0; i < nthreads; i++) pthread_join(ths[i], NULL);
    double secs = (double)(now_ns() - t0) / 1e9;

    uint64_t total_req = 0, total_err = 0;
    size_t total_lat = 0;
    for (int i = 0; i < nthreads; i++) {
        total_req += args[i].requests;
        total_err += args[i].errors;
        total_lat += args[i].lat_len;
    }
    uint64_t *all = malloc((total_lat ? total_lat : 1) * sizeof(uint64_t));
    size_t off = 0;
    for (int i = 0; i < nthreads; i++) {
        memcpy(all + off, args[i].lat_us, args[i].lat_len * sizeof(uint64_t));
        off += args[i].lat_len;
        free(args[i].lat_us);
    }
    qsort(all, total_lat, sizeof(uint64_t), cmp_u64);
    uint64_t p50 = total_lat ? all[total_lat / 2] : 0;
    uint64_t p99 = total_lat ? all[(size_t)(total_lat * 0.99)] : 0;
    printf("KQ_LOAD path=%s threads=%d conns=%d dur=%.2fs rps=%.0f total=%llu errors=%llu p50_us=%llu p99_us=%llu\n",
           path, nthreads, total_conns, secs, (double)total_req / secs,
           (unsigned long long)total_req, (unsigned long long)total_err,
           (unsigned long long)p50, (unsigned long long)p99);
    free(all); free(ths); free(args);
    return 0;
}
