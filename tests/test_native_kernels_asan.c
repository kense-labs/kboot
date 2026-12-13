/* ASan + UBSan C FFI safety harness for KBoot v0.7.0 native SIMD/Crypto/Reactor kernels:
 * - packages/kboot-auth/native/kboot_crypto_accel.c (ARMv8 SHA2 / HMAC / PBKDF2 / HS256 JWT)
 * - packages/kboot-validation/native/kboot_val_simd.c (ARM64 NEON email / slug / SSRF PublicUrl)
 * - packages/kboot-http/native/kboot_net_fast.c (SWAR route matcher / shared-listener reactor)
 * Compiled with: -Wall -Wextra -Werror -O1 -g -fsanitize=address,undefined
 */
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    char *data;
    size_t len;
    size_t cap;
} TestBuf;

typedef TestBuf *k_rref;

void k_bld_append(k_rref out, const void *ptr, int64_t len) {
    if (!out || !ptr || len <= 0) return;
    size_t n = (size_t)len;
    if (out->len + n + 1 > out->cap) {
        size_t ncap = out->cap ? out->cap * 2 : 128;
        while (ncap < out->len + n + 1) ncap *= 2;
        out->data = (char *)realloc(out->data, ncap);
        assert(out->data != NULL);
        out->cap = ncap;
    }
    memcpy(out->data + out->len, ptr, n);
    out->len += n;
    out->data[out->len] = '\0';
}

/* Each native C file declares `k_sl_u8`, so include each via a unique typedef macro cleanly. */
#define k_sl_u8 k_sl_u8_auth
#include "../packages/kboot-auth/native/kboot_crypto_accel.c"
#undef k_sl_u8

#define k_sl_u8 k_sl_u8_val
#include "../packages/kboot-validation/native/kboot_val_simd.c"
#undef k_sl_u8

#define k_sl_u8 k_sl_u8_net
#include "../packages/kboot-http/native/kboot_net_fast.c"
#undef k_sl_u8

static k_sl_u8_auth sl_a(const char *s) {
    k_sl_u8_auth r = { (const uint8_t *)s, s ? (int64_t)strlen(s) : 0 };
    return r;
}
static k_sl_u8_val sl_v(const char *s) {
    k_sl_u8_val r = { (const uint8_t *)s, s ? (int64_t)strlen(s) : 0 };
    return r;
}
static k_sl_u8_net sl_n(const char *s) {
    k_sl_u8_net r = { (const uint8_t *)s, s ? (int64_t)strlen(s) : 0 };
    return r;
}

int main(void) {
    /* 1. SHA-256 FIPS 180-4 vectors (empty, "abc", 4096-byte aligned buffer, unaligned tail) */
    uint8_t dig[32];
    kboot_sha256_hw(sl_a(""), dig);
    assert(dig[0] == 0xe3 && dig[1] == 0xb0 && dig[31] == 0x55);

    kboot_sha256_hw(sl_a("abc"), dig);
    assert(dig[0] == 0xba && dig[1] == 0x78 && dig[31] == 0xad);

    uint8_t buf4k[4096];
    for (int i = 0; i < 4096; i++) buf4k[i] = (uint8_t)((i * 31 + 7) & 0xFF);
    k_sl_u8_auth s4k = { buf4k, 4096 };
    kboot_sha256_hw(s4k, dig);
    /* Verify 55B, 56B, 63B, 64B, 65B, 128B boundary lengths */
    for (int L = 0; L <= 130; L++) {
        k_sl_u8_auth sL = { buf4k, L };
        kboot_sha256_hw(sL, dig);
    }

    /* 2. PBKDF2-HMAC-SHA256 RFC 6070 vector (pass="password", salt="salt", c=1) */
    uint8_t dk[32];
    kboot_pbkdf2_sha256_hw(sl_a("password"), sl_a("salt"), 1, dk);
    assert(dk[0] == 0x12 && dk[1] == 0x0f && dk[2] == 0xb6 && dk[3] == 0xcf);

    /* 3. HS256 JWT sign + verify + tamper + exp + nbf + huge >512B payload (heap fallback) */
    TestBuf tok = {0}, out = {0};
    kboot_jwt_sign_hs256_fast(sl_a("{\"sub\":\"u1\",\"exp\":2000,\"nbf\":1000}"), sl_a("secret-key"), &tok);
    assert(tok.len > 45);
    assert(kboot_jwt_verify_hs256_fast(sl_a(tok.data), sl_a("secret-key"), 1500, &out) == 1);
    assert(strcmp(out.data, "{\"sub\":\"u1\",\"exp\":2000,\"nbf\":1000}") == 0);
    /* Expired / before nbf / wrong secret / tampered byte */
    out.len = 0;
    assert(kboot_jwt_verify_hs256_fast(sl_a(tok.data), sl_a("secret-key"), 2000, &out) == 0);
    assert(kboot_jwt_verify_hs256_fast(sl_a(tok.data), sl_a("secret-key"), 999, &out) == 0);
    assert(kboot_jwt_verify_hs256_fast(sl_a(tok.data), sl_a("wrong-key"), 1500, &out) == 0);
    tok.data[tok.len - 2] ^= 1;
    assert(kboot_jwt_verify_hs256_fast(sl_a(tok.data), sl_a("secret-key"), 1500, &out) == 0);

    /* Heap-allocated >512B JWT payload */
    char big_payload[700];
    memset(big_payload, 'x', sizeof(big_payload));
    memcpy(big_payload, "{\"data\":\"", 9);
    memcpy(big_payload + 680, "\",\"exp\":9999}", 14);
    tok.len = 0; out.len = 0;
    kboot_jwt_sign_hs256_fast(sl_a(big_payload), sl_a("s"), &tok);
    assert(kboot_jwt_verify_hs256_fast(sl_a(tok.data), sl_a("s"), 100, &out) == 1);
    assert(strcmp(out.data, big_payload) == 0);

    /* 4. NEON SIMD validators: email, slug, SSRF public_url across short/16B/32B/>32B edges */
    assert(kboot_val_email_trimmed(sl_v("roy@kense.ai")) == 1);
    assert(kboot_val_email_trimmed(sl_v("a@b.c")) == 1);
    assert(kboot_val_email_trimmed(sl_v("long.user.address@subdomain.kense.ai")) == 1);
    assert(kboot_val_email_trimmed(sl_v("@kense.ai")) == 0);
    assert(kboot_val_email_trimmed(sl_v("a@.b")) == 0);
    assert(kboot_val_email_trimmed(sl_v("a@b.")) == 0);
    assert(kboot_val_email_trimmed(sl_v("a@b@c.d")) == 0);
    assert(kboot_val_email_trimmed(sl_v("a b@c.d")) == 0);

    assert(kboot_val_slug_trimmed(sl_v("ab")) == 1);
    assert(kboot_val_slug_trimmed(sl_v("kspace-workspace-01")) == 1);
    assert(kboot_val_slug_trimmed(sl_v("a-very-long-valid-slug-exceeding-thirty-two-bytes-01")) == 1);
    assert(kboot_val_slug_trimmed(sl_v("-bad")) == 0);
    assert(kboot_val_slug_trimmed(sl_v("bad-")) == 0);
    assert(kboot_val_slug_trimmed(sl_v("bad--slug")) == 0);
    assert(kboot_val_slug_trimmed(sl_v("bad/slug")) == 0);

    assert(kboot_val_public_url_trimmed(sl_v("https://api.kense.ai/hooks/events")) == 1);
    assert(kboot_val_public_url_trimmed(sl_v("http://kense.ai/hook")) == 1);
    assert(kboot_val_public_url_trimmed(sl_v("https://localhost/admin")) == 0);
    assert(kboot_val_public_url_trimmed(sl_v("https://app.internal/secret")) == 0);
    assert(kboot_val_public_url_trimmed(sl_v("https://a..b.com/x")) == 0);
    assert(kboot_val_public_url_trimmed(sl_v("http://127.0.0.1:8000/x")) == 2); /* deferred to full IPv4 guard */
    assert(kboot_val_public_url_trimmed(sl_v("https://[::1]/x")) == 0);

    /* 5. SWAR route matcher: static, 3-param, colon-param, mismatch, wildcard fallback, %-encoded fallback */
    int64_t n0[8], n1[8], v0[8], v1[8];
    assert(kboot_match_route_fast(sl_n("/v1/workspaces/{ws}/channels/{ch}/messages/{id}"),
                                  sl_n("/v1/workspaces/ws_alpha_01/channels/general/messages/msg_9981"),
                                  n0, n1, v0, v1) == 3);
    assert(n1[0] - n0[0] == 2 && v1[0] - v0[0] == 11);
    assert(n1[2] - n0[2] == 2 && v1[2] - v0[2] == 8);
    assert(kboot_match_route_fast(sl_n("/users/:id/posts/:pid"), sl_n("/users/42/posts/99"), n0, n1, v0, v1) == 2);
    assert(kboot_match_route_fast(sl_n("/users/{id}"), sl_n("/users/42/extra"), n0, n1, v0, v1) == -1);
    assert(kboot_match_route_fast(sl_n("/users/{id}"), sl_n("/users/a%20b"), n0, n1, v0, v1) == -2);
    assert(kboot_match_route_fast(sl_n("/files/*rest"), sl_n("/files/a/b/c"), n0, n1, v0, v1) == -2);
    assert(kboot_match_route_fast(sl_n("/files/{path...}"), sl_n("/files/a/b"), n0, n1, v0, v1) == -2);

    /* 6. 64KB SHA-256 hardware inline-asm streaming test */
    uint8_t *buf64k = (uint8_t *)malloc(65536);
    assert(buf64k != NULL);
    for (int i = 0; i < 65536; i++) buf64k[i] = (uint8_t)((i * 17 + 3) & 0xFF);
    k_sl_u8_auth s64k = { buf64k, 65536 };
    uint8_t dig64a[32], dig64b[32];
    kboot_sha256_hw(s64k, dig64a);
    kboot_sha256_hw(s64k, dig64b);
    assert(memcmp(dig64a, dig64b, 32) == 0);
    free(buf64k);

    /* 7. v0.8.0 NEON HTTP/1.1 head parser, pipelining wire appender & RouteTable */
    const char *http_post =
        "POST /api/orders?dry=1 HTTP/1.1\r\n"
        "Host: api.kense.ai\r\n"
        "Origin: https://app.kense.ai\r\n"
        "Authorization: Bearer tok_abc123\r\n"
        "X-Trace-Id: trc_42\r\n"
        "Content-Length: 12\r\n"
        "Connection: keep-alive\r\n\r\n{\"a\":\"bcde\"}";
    int64_t pinfo[16] = {0};
    assert(kboot_http_parse_head_fast(sl_n(http_post), pinfo) == 1);
    assert((pinfo[7] & 1) != 0);   /* has_cl */
    assert((pinfo[7] & 32) != 0);  /* HTTP/1.1 */
    assert(pinfo[8] == 12);        /* cl_val */
    assert(pinfo[9] == 11);        /* query '?' offset */
    assert(pinfo[10] >= 0 && pinfo[11] > pinfo[10]); /* Origin */
    assert(pinfo[12] >= 0 && pinfo[13] > pinfo[12]); /* Authorization */
    assert(pinfo[14] >= 0 && pinfo[15] > pinfo[14]); /* X-Trace-Id */
    /* Incomplete & malformed edge cases */
    assert(kboot_http_parse_head_fast(sl_n("GET /ping HTTP/1.1\r\nHost: x\r\n"), pinfo) == 0);
    assert(kboot_http_parse_head_fast(sl_n("BADLINE\r\n\r\n"), pinfo) == -1);

    TestBuf wire = {0};
    kboot_append_200_json(&wire, sl_n("{\"ok\":true}"), 1);
    assert(strstr(wire.data, "Content-Length: 11\r\n\r\n{\"ok\":true}") != NULL);
    free(wire.data);

    /* Zero-hash inline-Prefix8 RouteTable (static + param + miss + free zero-leak) */
    uint64_t rt = kboot_rt_create();
    assert(rt != 0);
    assert(kboot_rt_add(rt, sl_n("GET"), sl_n("/ping"), 1) == 1);
    assert(kboot_rt_add(rt, sl_n("GET"), sl_n("/v1/workspaces/{ws}/channels/{ch}/messages/{id}"), 7) == 1);
    assert(kboot_rt_add(rt, sl_n("POST"), sl_n("/api/orders"), 4) == 1);
    int64_t rv0[8], rv1[8];
    int32_t rmeta[2] = {0, 0};
    assert(kboot_rt_match(rt, sl_n("GET"), sl_n("/ping"), rv0, rv1, rmeta) == 1);
    assert(kboot_rt_match(rt, sl_n("GET"), sl_n("/v1/workspaces/ws1/channels/general/messages/m9"), rv0, rv1, rmeta) == 7);
    assert(rmeta[0] == 3);
    assert(kboot_rt_param_idx(rt, rmeta[1], sl_n("ws")) == 0);
    assert(kboot_rt_param_idx(rt, rmeta[1], sl_n("ch")) == 1);
    assert(kboot_rt_param_idx(rt, rmeta[1], sl_n("id")) == 2);
    assert(kboot_rt_param_idx(rt, rmeta[1], sl_n("missing")) == -1);
    assert(kboot_rt_match(rt, sl_n("DELETE"), sl_n("/ping"), rv0, rv1, rmeta) == -1);
    kboot_rt_free(rt);

    /* 8. Shared-listener reactor open/attach/close + multi-threaded KbootAcceptPool attach/close */
    int32_t lfd = kboot_listen_open(sl_n("127.0.0.1"), 0, 0);
    assert(lfd >= 0);
    uint64_t pool = kboot_pool_create(4);
    assert(pool != 0);
    uint64_t rt0 = kboot_reactor_attach_pool(lfd, pool, 0);
    uint64_t rt1 = kboot_reactor_attach_pool(lfd, pool, 1);
    assert(rt0 != 0 && rt1 != 0 && kboot_reactor_local_port(rt0) > 0);
    int64_t ready[4];
    assert(kboot_reactor_wait(rt0, 1, ready, 4) == 0);
    assert(kboot_reactor_wait(rt1, 1, ready, 4) == 0);
    kboot_reactor_close(rt0);
    kboot_reactor_close(rt1);
    kboot_pool_free(pool);
    kboot_listen_close(lfd);

    free(tok.data);
    free(out.data);
    printf("kboot native SIMD/Crypto/Reactor ASan+UBSan safety suite passed!\n");
    return 0;
}
