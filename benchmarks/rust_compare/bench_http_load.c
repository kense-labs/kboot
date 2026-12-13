// Fast multi-threaded HTTP/1.1 Keep-Alive, Pipelining & Full-Stack POST Load Generator
// Usage:
//   ./bench_http_load <port> <path> <conns> <duration_sec> [--pipeline N] [--post-auth JWT BODY]
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

typedef struct {
    int port;
    const char *req_buf;
    size_t req_len;
    int pipeline;
    int duration_sec;
    uint64_t requests;
    uint64_t errors;
    uint64_t *lat_us;
    size_t lat_cap;
    size_t lat_len;
} WorkerArg;

static inline uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static int connect_loopback(int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static int send_all(int fd, const char *p, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = send(fd, p + off, len - off, 0);
        if (n > 0) { off += (size_t)n; continue; }
        if (n < 0 && errno == EINTR) continue;
        return 0;
    }
    return 1;
}

/* Parse `count` complete HTTP/1.1 responses from `fd` using reusable buffer `buf`.
 * Returns number of 2xx responses parsed (== count on full success), or -1 on transport error. */
static int read_http_responses(int fd, char *buf, size_t cap, int count) {
    size_t used = 0;
    size_t pos = 0;
    int ok_2xx = 0;
    for (int r = 0; r < count; r++) {
        size_t hdr_end = 0;
        long content_len = -1;
        for (;;) {
            if (hdr_end == 0 && used - pos >= 4) {
                for (size_t i = pos; i + 3 < used; i++) {
                    if (buf[i] == '\r' && buf[i+1] == '\n' && buf[i+2] == '\r' && buf[i+3] == '\n') {
                        hdr_end = i + 4;
                        buf[i] = '\0';
                        char *cl = strcasestr(buf + pos, "Content-Length:");
                        content_len = cl ? strtol(cl + 15, NULL, 10) : 0;
                        buf[i] = '\r';
                        break;
                    }
                }
            }
            if (hdr_end > 0 && content_len >= 0 && used >= hdr_end + (size_t)content_len) {
                if (hdr_end - pos >= 12 && buf[pos + 9] == '2') ok_2xx++;
                pos = hdr_end + (size_t)content_len;
                break;
            }
            if (pos > 0 && pos == used) { pos = 0; used = 0; }
            else if (pos > cap / 2) {
                size_t rem = used - pos;
                memmove(buf, buf + pos, rem);
                used = rem; pos = 0;
                if (hdr_end > 0) hdr_end -= pos;
            }
            if (used >= cap) return -1;
            ssize_t n = recv(fd, buf + used, cap - used, 0);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) return -1;
            used += (size_t)n;
        }
    }
    return ok_2xx;
}

static void *worker_fn(void *p) {
    WorkerArg *arg = (WorkerArg *)p;
    char *buf = malloc(131072);
    int fd = connect_loopback(arg->port);
    uint64_t end_ns = now_ns() + (uint64_t)arg->duration_sec * 1000000000ULL;

    while (now_ns() < end_ns) {
        if (fd < 0) {
            fd = connect_loopback(arg->port);
            if (fd < 0) { arg->errors++; usleep(1000); continue; }
        }
        uint64_t t0 = now_ns();
        if (!send_all(fd, arg->req_buf, arg->req_len)) {
            close(fd); fd = -1; arg->errors += (uint64_t)arg->pipeline; continue;
        }
        int ok = read_http_responses(fd, buf, 131072, arg->pipeline);
        uint64_t dt_us = (now_ns() - t0) / 1000;
        if (ok == arg->pipeline) {
            arg->requests += (uint64_t)arg->pipeline;
            if (arg->lat_len < arg->lat_cap) arg->lat_us[arg->lat_len++] = dt_us;
        } else {
            arg->errors += (uint64_t)(ok >= 0 ? (arg->pipeline - ok) : arg->pipeline);
            if (ok < 0) { close(fd); fd = -1; }
        }
    }
    if (fd >= 0) close(fd);
    free(buf);
    return NULL;
}

static int cmp_u64(const void *a, const void *b) {
    uint64_t va = *(const uint64_t *)a, vb = *(const uint64_t *)b;
    return (va > vb) - (va < vb);
}

int main(int argc, char **argv) {
    if (argc < 5) {
        fprintf(stderr, "Usage: %s <port> <path> <conns> <duration_sec> [--pipeline N] [--post-auth JWT BODY]\n", argv[0]);
        return 2;
    }
    int port = atoi(argv[1]);
    const char *path = argv[2];
    int conns = atoi(argv[3]);
    int dur = atoi(argv[4]);
    int pipeline = 1;
    const char *jwt = NULL;
    const char *body = NULL;

    for (int i = 5; i < argc; i++) {
        if (strcmp(argv[i], "--pipeline") == 0 && i + 1 < argc) {
            pipeline = atoi(argv[++i]);
            if (pipeline < 1) pipeline = 1;
            if (pipeline > 32) pipeline = 32;
        } else if (strcmp(argv[i], "--post-auth") == 0 && i + 2 < argc) {
            jwt = argv[++i];
            body = argv[++i];
        }
    }

    char single_req[2048];
    int single_len;
    if (jwt && body) {
        single_len = snprintf(single_req, sizeof(single_req),
            "POST %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nAuthorization: Bearer %s\r\nContent-Type: application/json\r\nContent-Length: %zu\r\nConnection: keep-alive\r\n\r\n%s",
            path, port, jwt, strlen(body), body);
    } else {
        single_len = snprintf(single_req, sizeof(single_req),
            "GET %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: keep-alive\r\n\r\n",
            path, port);
    }
    size_t batch_len = (size_t)single_len * (size_t)pipeline;
    char *batch_req = malloc(batch_len + 1);
    for (int i = 0; i < pipeline; i++) {
        memcpy(batch_req + (size_t)i * (size_t)single_len, single_req, (size_t)single_len);
    }

    pthread_t *ths = calloc((size_t)conns, sizeof(pthread_t));
    WorkerArg *args = calloc((size_t)conns, sizeof(WorkerArg));
    for (int i = 0; i < conns; i++) {
        args[i].port = port;
        args[i].req_buf = batch_req;
        args[i].req_len = batch_len;
        args[i].pipeline = pipeline;
        args[i].duration_sec = dur;
        args[i].lat_cap = 200000;
        args[i].lat_us = malloc(args[i].lat_cap * sizeof(uint64_t));
    }

    uint64_t t0 = now_ns();
    for (int i = 0; i < conns; i++) pthread_create(&ths[i], NULL, worker_fn, &args[i]);
    for (int i = 0; i < conns; i++) pthread_join(ths[i], NULL);
    double secs = (double)(now_ns() - t0) / 1e9;

    uint64_t total_req = 0, total_err = 0;
    size_t total_lat = 0;
    for (int i = 0; i < conns; i++) {
        total_req += args[i].requests;
        total_err += args[i].errors;
        total_lat += args[i].lat_len;
    }
    uint64_t *all = malloc((total_lat ? total_lat : 1) * sizeof(uint64_t));
    size_t off = 0;
    for (int i = 0; i < conns; i++) {
        memcpy(all + off, args[i].lat_us, args[i].lat_len * sizeof(uint64_t));
        off += args[i].lat_len;
        free(args[i].lat_us);
    }
    qsort(all, total_lat, sizeof(uint64_t), cmp_u64);
    uint64_t p50 = total_lat ? all[total_lat / 2] : 0;
    uint64_t p99 = total_lat ? all[(size_t)(total_lat * 0.99)] : 0;
    printf("HTTP_LOAD path=%s conns=%d pipe=%d dur=%.2fs rps=%.0f total=%llu errors=%llu p50_us=%llu p99_us=%llu\n",
           path, conns, pipeline, secs, (double)total_req / secs,
           (unsigned long long)total_req, (unsigned long long)total_err,
           (unsigned long long)p50, (unsigned long long)p99);
    free(all); free(ths); free(args); free(batch_req);
    return 0;
}
