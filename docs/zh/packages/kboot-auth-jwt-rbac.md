# `kboot-auth`：JWT 零停机密钥轮换（`JwtKeyRing`）与多主体 RBAC / ResourceAcl

> **源码位置**：`packages/kboot-auth/kboot_auth.k`（L519–L804, L960–L1214）  
> **核心职责**：提供带严格 `iss`/`aud`/`exp`/`leeway` 校验的 HS256 JWT 引擎、支持多 `kid` 平滑轮换与瞬时吊销的 `JwtKeyRing`，以及面向人类/AI 代理/机器服务的细粒度 RBAC + 资源 ACL 授权模型。

## 1. JWT 签发、严格验签与 `JwtKeyRing` 零停机轮换 API

`JwtKeyRing` 是 `root struct`（模块级或 `main()` 局部持有，按 `&` 传入）：

| 函数 / 流畅方法 | 签名 | 行为说明 |
| :--- | :--- | :--- |
| `jwt_sign_hs256` | `jwt_sign_hs256(payload_json, secret, out)` | 签发标准 HS256 JWT（Header 固定 `{"alg":"HS256","typ":"JWT"}`） |
| `jwt_sign_hs256_kid` | `jwt_sign_hs256_kid(payload_json, kid, secret, out) -> bool` | 在 Header 中写入 `"kid"`，配合 `JwtKeyRing` 做多密钥轮换 |
| `jwt_verify_hs256` | `jwt_verify_hs256(token, secret, now_sec, payload_out&) -> bool` | 常量时间验签 + `exp` 过期检查（拒绝 `alg: none` 等算法降级攻击） |
| `jwt_verify_hs256_strict` | `jwt_verify_hs256_strict(token, secret, now_sec, iss, aud, leeway_sec, payload_out&) -> bool` | 额外严格校验签发者 `iss`、受众 `aud`、`nbf` 与时钟容忍 `leeway_sec` |
| `jwt_verify_hs256_rotated` | `jwt_verify_hs256_rotated(token, primary, previous, now_sec, payload_out&) -> bool` | 双密钥无缝过渡（无需 `kid` 时的轻量轮换） |
| `ring.add(kid, secret)` | `add(ring, kid, secret) -> JwtKeyRing&` | 向密钥环注册一个有效密钥槽 |
| `ring.revoke(kid)` | `revoke(ring, kid) -> JwtKeyRing&` | 立即吊销指定 `kid`，该密钥签发的所有历史 Token 瞬间失效 |
| `ring.verify_hs256(...)` | `verify_hs256(ring, token, now_sec, iss, aud, leeway, out&) -> bool` | 按 Header `kid` 精确定位密钥并执行严格验签 |
| `ed25519_keygen` / `jwt_sign_eddsa` / `jwt_verify_eddsa` | 纯 K RFC 8032 / 8037 `EdDSA` | 非对称 Ed25519 JWT 签发与严格验签（零 C / OpenSSL 依赖） |
| `es256_keygen` / `jwt_sign_es256` / `jwt_verify_es256` | 纯 K ECDSA P-256 `ES256` | 非对称 ES256 JWT 签发与严格验签 |
| `jwks_add_es256` / `jwks_add_ed25519` / `jwks_export_json` / `jwks_refresh_json` / `jwks_revoke` / `jwt_verify_jwks` | 多算法 OIDC `JwksKeyRing` | 标准 `/.well-known/jwks.json` 导出/同步，支持 TTL 新鲜度校验、粘性吊销墓碑（防旧快照复活）与按 `kid` 强绑定算法（`JwksKeyRotation.tla` 证明） |

## 2. 多主体 RBAC 与 `ResourceAcl` 授权矩阵

```k
enum PrincipalKind { Anonymous, Human, Agent, Machine }
enum Right         { Read, Act, Share, Admin }

struct Principal {
    kind: PrincipalKind = PrincipalKind.Anonymous,
    email: u8[..127] = "",
    role: u8[..31] = "viewer", // owner(40) > admin(30) > member(20) > viewer(10)
    agent_name: u8[..63] = "",
    owner_email: u8[..127] = "",
    workspace_id: u8[..63] = "",
}
```

| 方法 / 函数 | 签名 | 说明 |
| :--- | :--- | :--- |
| `role_rank` / `role_at_least` / `p.has_role` | `role_at_least(role, min_role) -> bool` | 按层级比较角色权限（`owner >= admin >= member >= viewer`） |
| `scopes_allow` | `scopes_allow(granted_csv, required) -> bool` | 检查 OAuth / API Key 逗号分隔权限 Scope（支持通配符） |
| `can_access` | `can_access(p, res, grants, right) -> bool` | 综合评估租户隔离 `workspace_id`、资源所有者、角色等级、`visibility` 与显式 `GrantEntry` 授权表 |
| `p.can_read` / `.can_act` / `.can_share` / `.can_admin` | `can_read(p, res, grants) -> bool` | 四大权限快捷方法 |
| `p.authorize` | `authorize(p, res, grants, right) -> DomainError` | 无权时直接返回 `err_forbidden(...)`（自动映射 HTTP 403） |

## 3. 完整轮换 + 授权单元测试范式

```k
var ring = JwtKeyRing { .. };
let _ = ring.add("k1", "secret-v1").add("k2", "secret-v2");
var t1: u8[>..] = [];
assert(kboot_auth::jwt_sign_hs256_kid("{\"sub\":\"u1\",\"iss\":\"kb\",\"aud\":\"api\",\"exp\":4000000000}", "k1", "secret-v1", t1));

var claims: u8[>..] = [];
assert(ring.verify_hs256(t1[..], 1700000000, "kb", "api", 15, claims));
let _ = ring.revoke("k1");
assert(!ring.verify_hs256(t1[..], 1700000000, "kb", "api", 15, claims)); // 吊销立即生效
```

- 上一篇：[kboot-auth · 纯 K 密码学与 PBKDF2](kboot-auth.html)
- 下一篇：[kboot-auth · API Key、签名 Cookie、CSRF 与 PKCE](kboot-auth-apikey-pkce.html)
