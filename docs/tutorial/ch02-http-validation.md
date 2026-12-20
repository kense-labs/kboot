# Chapter 2: HTTP Routing, JWT Key Rotation, RBAC & 128B LUT Validation

> **Goals**: Master KBoot's full web security pipeline — two-pass specificity routing, zero-downtime `JwtKeyRing` key rotation, `Principal` + `ResourceAcl` RBAC/ACL, `bind_and_validate` structured 422 errors, three-state `kboot_validation::Patch<T>`, and `@PublicUrl` SSRF defense.

## 2.1 The 7-Stage Request Pipeline

Every request entering `kboot::handle_app_request` passes deterministically through:
1. **Built-in ops endpoints**: `/healthz`, `/readyz`, `/metrics`, `/openapi.json`, `/routes`.
2. **Path normalization**: `normalize_request_path` strips redundant slashes and rejects `..` traversal.
3. **Specificity-first route dispatch**: literal segments always beat `{param}` segments.
4. **Named middleware chain**: `@UseMiddleware("name")` invokes `kboot_middlewares::*` handlers in order.
5. **Auth & role guard**: `@RequireAuth` / `@RequireRole("operator")` invokes your `CheckAuth` callback.
6. **Rate limiting & headers**: `@Throttle(max, window_ms)` enforces thread-safe `RateLimiter` (`429`), while `@CacheControl` and `@Deprecated` emit response headers.
7. **DTO binding & validation**: `kboot_http::bind_and_validate` parses JSON and evaluates all 13 field decorators in one pass.

## 2.2 Zero-Downtime `JwtKeyRing` Rotation

```k
var g_keyring = JwtKeyRing { .. };

fn init_keys() {
    let _ = g_keyring
        .add("k1", "old-prod-secret-2026q1")
        .add("k2", "new-prod-secret-2026q2");
}

fn issue_token(user_id: const u8[:], role: const u8[:], tok_out: u8[>..]&) -> bool {
    var payload: u8[>..] = [];
    format(payload, "{\"sub\":\"", user_id, "\",\"role\":\"", role,
           "\",\"iss\":\"kboot-api\",\"aud\":\"billing\",\"exp\":",
           kboot_ddd::now_sec() + 3600, "}");
    return kboot_auth::jwt_sign_hs256_kid(payload[..], "k2", "new-prod-secret-2026q2", tok_out);
}
```

Verification checks constant-time HMAC (`ct_eq`), `exp`, `iss`, `aud`, and clock leeway (`30s`). Once old tokens expire, call `g_keyring.revoke("k1")` with zero downtime.

## 2.3 Fine-Grained RBAC & Resource ACL (`Principal` + `ResourceAcl`)

```k
let actor = Principal {
    kind: kboot_auth::PrincipalKind.Human,
    email: "bob@acme.io",
    role: "member", // owner(40) > admin(30) > member(20) > viewer(10)
    workspace_id: "ws_acme",
    ..
};
let doc = ResourceAcl {
    owner_kind: "human", owner_id: "alice@acme.io", owner_email: "alice@acme.io",
    visibility: "private", workspace_id: "ws_acme",
};
var grants: GrantEntry[1] = [
    GrantEntry { grantee_kind: "human", grantee_id: "bob@acme.io", can_read: true, can_act: false, can_share: false }
];
assert(actor.can_read(doc, grants[..]));
let err = actor.authorize(doc, grants[..], kboot_auth::Right.Admin); // HTTP 403
```

## 2.4 Zero-Reflection DTO Validation, `@PublicUrl` SSRF Blocking & `@Sensitive`

```k
struct CreateTenantInput {
    @Required @Slug slug: u8[..63] = "",
    @Required @MinLen(2) @MaxLen(80) name: u8[..127] = "",
    @Required @Email @JsonName("ownerEmail") owner_email: u8[..127] = "",
    @Range(1, 10000) @JsonName("seatLimit") seat_limit: i64 = 10,
    @OneOf("starter,pro,enterprise") plan: u8[..31] = "starter",
    @PublicUrl @JsonName("webhookUrl") webhook_url: u8[..255] = "",
    @Sensitive @JsonIgnore @JsonName("adminPassword") admin_password: u8[..127] = "",
}
```

`@PublicUrl` rejects non-`http`/`https` schemes, loopback (`127.0.0.0/8`, `::1`), RFC1918 private nets, cloud metadata `169.254.169.254`, and obfuscated decimal/hex/octal IPs. `kboot_validation::format_safe_json(input, out)` replaces `@Sensitive` fields with `"[REDACTED]"` for audit logging.

## 2.5 Three-State `kboot_validation::Patch<T>`

`Patch<T>` distinguishes omitted (`Missing`), explicit `null` (`Null`), and provided values (`Present { value: T }`). Always access `v.value` on `Present v` and put a trailing comma on every `match` arm:

```k
fn apply_tenant_patch(
    tenant: kboot_models::Tenant&,
    name_p: kboot_validation::Patch<u8[..127]>,
    hook_p: kboot_validation::Patch<u8[..255]>
) -> DomainError {
    match name_p {
        Missing => {},
        Null => { return kboot_ddd::err_validation("name", "tenant name cannot be null"); },
        Present v => {
            if v.value.len < 2 { return kboot_ddd::err_validation("name", "min length 2"); }
            tenant.name = v.value;
        },
    }
    match hook_p {
        Missing => {},
        Null => { tenant.webhook_url = ""; },
        Present u => {
            if !kboot_validation::is_safe_public_url(u.value[..]) {
                return kboot_ddd::err_validation("webhook_url", "SSRF blocked");
            }
            tenant.webhook_url = u.value;
        },
    }
    return kboot_ddd::ok_err();
}
```

## 2.6 Exercises

1. Inspect [examples/orders_api/tests/test_orders_api.k](../../examples/orders_api/tests/test_orders_api.k.html) and add a `@Patch("/v1/orders/{id}")` route using `kboot_validation::Patch<u8[..31]>`.
2. Verify `kboot_auth::role_at_least("admin", "operator")` and write a `JwtKeyRing` rotation + revocation test.

- Previous: [Chapter 1 · Mental Model](ch01-mental-model.html)
- Next: [Chapter 3 · DDD Modeling, Value Objects & UoW](ch03-ddd-modeling.html)
- Reference: [kboot-http](../packages/kboot-http.html) · [kboot-auth JWT & RBAC](../packages/kboot-auth-jwt-rbac.html) · [kboot-validation Patch<T>](../packages/kboot-validation-patch-json.html)
