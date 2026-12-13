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

    /* 6. Shared-listener reactor open/attach/close */
    int32_t lfd = kboot_listen_open(sl_n("127.0.0.1"), 0, 0);
    assert(lfd >= 0);
    uint64_t r = kboot_reactor_attach(lfd, 1);
    assert(r != 0 && kboot_reactor_local_port(r) > 0);
    int64_t ready[4];
    assert(kboot_reactor_wait(r, 1, ready, 4) == 0);
    kboot_reactor_close(r);

    free(tok.data);
    free(out.data);
    printf("kboot native SIMD/Crypto/Reactor ASan+UBSan safety suite passed!\n");
    return 0;
}
