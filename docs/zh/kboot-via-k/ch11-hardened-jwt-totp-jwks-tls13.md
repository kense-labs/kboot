# 第 11 章 · 加固 JWT 声明解析、TOTP 防重放、JWKS 墓碑与 TLS 1.3 双缓冲

真实生产中的身份认证事故大多不发生在密码算法本身，而是发生在算法周围的工程边界：`nbf` 整数下溢、网关与后端对重复 JSON 键解析不一致、90 秒 TOTP 同窗重放、陈旧 CDN 复活已吊销 JWKS 公钥，或证书热轮换时的半截撕裂读。本章剖析 `kboot-auth` 与纯 K TLS 1.3 栈如何逐一封死这些缺口。

---

## 11.1 `jwt_verify_hs256_strict` 拦截的五类验签后绕过

`packages/kboot-auth/kboot_auth.k:622-688` 在常量时间验签之后，对声明 JSON 施加六道硬防线：

```k
json::each_member(pr) { key =>
    if find(key, "\\") >= 0 {
        claim_bad = true;                                    // 1. 拒绝反斜杠转义键 ("\u0065xp")
        json::skip(pr);
    } else if key == "exp" {
        if has_exp { claim_bad = true; }                     // 2. 拒绝重复 "exp" 走私
        exp_val = json::read_int(pr);
        has_exp = true;
    } else if key == "nbf" {
        if has_nbf { claim_bad = true; }                     // 3. 拒绝重复 "nbf"
        nbf_val = json::read_int(pr);
        has_nbf = true;
    } ...
}
let lw = clamp(leeway_sec, 0, 86400);                        // 4. 时钟容差硬限 <= 24h
let expired = !has_exp || (now_sec - lw >= exp_val);         // 5. 强制要求 exp（拒绝永不过期令牌）
let not_yet = has_nbf && nbf_val > (kboot_ddd::I64_MIN_VAL + lw)
                      && (now_sec < nbf_val - lw);           // 6. 防止二进制补码 i64 下溢回绕！
```

特别注意第 6 条：在二进制补码硬件（`x86-64`/`ARM64`）上，若攻击者构造 `nbf = -9223372036854775808`（`I64_MIN_VAL`），直接算 `nbf_val - lw` 会向下回绕成极大的正数！减法前先检查 `nbf_val > I64_MIN_VAL + lw` 彻底封堵整数下溢绕过。

---

## 11.2 RFC 6238 TOTP 防重放围栏（`TotpReplayGuard.tla`）与恢复码

普通 RFC 6238 在 `[base_step - skew, base_step + skew]` 窗口（`skew=1, period=30` 时达 90 秒）内允许反复提交同一个 6 位码。`kboot_auth::totp_verify_fenced`（`kboot_auth.k:2056-2085`）跳过全部 `s <= last_used_step` 的时间步，常量时间扫完剩余窗口（不暴露偏移时序），通过后单调推进 `last_used_step`（配合 `UPDATE mfa_devices SET last_used_step = ? WHERE user_id = ? AND last_used_step < ?` 阻断并发双登录）。

一次性恢复码（`kboot_auth::recovery_codes_generate` / `recovery_code_consume`，`kboot_auth.k:2089-2125`）采用无歧义 32 字符表（`XXXX-XXXX`），仅落库 SHA-256 摘要，以 64 位位图 `used_mask: u64` 永久核销（`TotpReplayGuard.tla` 736 态 PASS）。

---

## 11.3 粘性 JWKS 吊销墓碑（`JwksKeyRotation.tla`）

非对称 OIDC 验签（`ES256` P-256 与 `EdDSA` Ed25519）面临两类威胁：
1. **算法混淆**：`kboot_auth::JwksKeyRing`（`kboot_auth.k:1569`）为每条密钥严格绑定注册 `alg`，拒绝任何 `alg` 不一致或 `alg:none` 的令牌；
2. **陈旧 CDN 复活已吊销密钥**：吊销泄露的 `kid` 时写入**永久粘性墓碑（`revoked = true`）**，即使后续定时 `jwks_refresh_json` 拉到滞后的 CDN 边缘旧快照，墓碑也会永久拦截该 `kid` 重返活跃集（`NoRevokedKeyResurrection`、`NoStaleOrAlgConfusionAccept`）。

---

## 11.4 纯 K RFC 8446 TLS 1.3 记录帧与双缓冲证书轮换（`TlsCertRotation.tla`）

在网络硬件边界，TLS 1.3 将字节流切分为最大 **16 KiB（`16,384 B`）明文记录**，采用 AEAD 认证加密（AES-128-GCM / ChaCha20-Poly1305；其中 ChaCha20 纯由 ARX 加法-循环移位-异或指令构成，即便在无 AES-NI 的硬件上也天然常量时间且零查表侧信道）。

在线轮换证书时原地覆写内存会导致并发握手读到半新半旧的撕裂 PEM。`TlsCertStore` 采用**无锁双缓冲槽位（`slot 0` / `slot 1`）+ 原子活动索引 + 单调 `tls_gen`**：先在非活动槽完成 PEM 解析与公私钥匹配校验，全部通过后再以 Release 原子写切换 `active_slot`，在途握手继续平稳读旧槽，新握手零锁竞争切入新证书（`TlsCertRotation.tla`）。

---

下一章：**[第 12 章 · 四层 DDD、编译期 CQRS、`Money`、乐观锁 CAS 与事务外箱 →](ch12-ddd-cqrs-cas-outbox.md)**
