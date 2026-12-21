# 第 11 章 · 加固 JWT 声明解析、TOTP 防重放、JWKS 墓碑与 TLS 1.3 双缓冲

真实生产中的认证事故大多不在密码学原语内部，而藏在周围的比特与协议边界：`nbf` 二进制补码整数下溢、网关与后端对重复 JSON 键解析不一致、90 秒 TOTP 重放窗、陈旧 CDN 复活已吊销公钥，或证书热轮换时的撕裂读。本章逐层拆解 `kboot-auth` 与纯 K TLS 1.3 栈的底层防护。

---

## 11.1 ALU 补码下溢与 `jwt_verify_hs256_strict` 封堵的五类攻击

`packages/kboot-auth/kboot_auth.k:622-688` 在常量时间 HMAC 验签之后，对声明 JSON 施加六道硬防线：

```k
json::each_member(pr) { key =>
    if find(key, "\\") >= 0 {
        claim_bad = true;                                    // 1. 拒绝 Unicode 转义键 ("\u0065xp")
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

**第 6 条在 CPU 补码算术上的深意**：`I64_MIN_VAL` 的精确位模式是 `0x8000_0000_0000_0000`（`-9,223,372,036,854,775,808`）。如果攻击者传入该极值，朴素实现执行 `nbf_val - 60` 会发生有符号减法下溢，符号位翻转成 `0x7FFF_FFFF_FFFF_FFC4`（公元 2920 亿年！）。减法前先校验 `nbf_val > I64_MIN_VAL + lw` 彻底消除硬件回绕。

| 攻击类型 | 朴素实现漏洞 | `jwt_verify_hs256_strict` 防护 |
| :--- | :--- | :--- |
| **算法混淆** | 接受 `alg: "none"` 或用公钥当 `HS256` 验签 | 严格绑定密钥算法（`HS256` vs `ES256`/`EdDSA`） |
| **重复键走私** | `{"exp":1000,"exp":9999999999}` 前后解析器取值冲突 | 出现重复 `exp`/`nbf`/`iss`/`aud` 直接拒收 |
| **转义键绕过** | `{"\u0065xp": 1000}` 绕过原始字符串比对 | 拒绝任何包含 `\` 的声明键 |
| **`nbf` 补码下溢** | `I64_MIN_VAL - lw` 回绕为极大正数 | 减法前强检 `nbf_val > I64_MIN_VAL + lw` |
| **缺失 `exp`** | 默认放行永不过期令牌 | `!has_exp` 无条件判过期 |

---

## 11.2 RFC 6238 动态截断、TOTP 防重放围栏（`TotpReplayGuard.tla`）与恢复码

RFC 6238 将 `step = floor(unix_sec / 30)` 按 8 字节大端输入 `HMAC-SHA1`，随后执行 **RFC 4226 动态截断**：取末字节低 4 位 `off = digest[19] & 0x0F`（`0..15`），读取 `digest[off..off+4]` 并以 `& 0x7FFFFFFF` 清零符号位消除跨架构有符号取模歧义，最后 `% 1_000_000`。

普通实现放行 `[base_step - skew, base_step + skew]` 整个 90 秒窗口，极易遭钓鱼重放。`kboot_auth::totp_verify_fenced`（`kboot_auth.k:2056-2085`）跳过所有 `s <= last_used_step`，常量时间扫完剩余槽位（不暴露命中偏移），放行后推进 `last_used_step`（配合 `UPDATE mfa_devices SET last_used_step = ? WHERE user_id = ? AND last_used_step < ?` 阻断并发双登录）。

一次性恢复码（`kboot_auth::recovery_codes_generate` / `recovery_code_consume`，`kboot_auth.k:2089-2125`）采用无歧义 32 字符表（`XXXX-XXXX`），仅存 SHA-256 摘要，以 64 位位图 `used_mask: u64` 永久核销（`TotpReplayGuard.tla` 736 态 PASS）。

---

## 11.3 粘性 JWKS 墓碑（`JwksKeyRotation.tla`）

`kboot_auth::JwksKeyRing`（`kboot_auth.k:1569`）为每把 `ES256`/`EdDSA` 公钥绑定精确 `alg`，并为吊销的 `kid` 写入**永久粘性墓碑（`revoked = true`）**——即便定时 `jwks_refresh_json` 命中陈旧 CDN 边缘节点，已吊销密钥也绝不复活（`NoRevokedKeyResurrection`、`NoStaleOrAlgConfusionAccept`）。

---

## 11.4 纯 K RFC 8446 TLS 1.3 记录帧与无锁双缓冲证书轮换（`TlsCertRotation.tla`）

TLS 1.3 线协议将应用密文封装为 **5 字节记录头 + 最大 16 KiB（`16,384 B`）载荷 + 16 字节 AEAD 认证标签**：

```
┌────────────┬──────────────────┬──────────────────┬───────────────────────────┬────────────┐
│ 0x17 (App) │ 0x03 0x03 (TLS)  │ be16(len<=16640) │ AEAD(plaintext || type)   │ 16B Tag    │
└────────────┴──────────────────┴──────────────────┴───────────────────────────┴────────────┘
```

ChaCha20-Poly1305 纯由 32 位 ARX（加-循环移位-异或）指令构成，即便在无 AES-NI 硬件加速的 CPU 上也天然常量时间且免疫 S-Box 缓存侧信道。

证书热轮换采用 `TlsCertStore` **无锁双缓冲（`slot 0` / `slot 1` + 原子 `active_slot` + `tls_gen`）**：先在非活动槽完成 PEM 解析与公私钥匹配校验，全部合法后再以 Release 原子写切换活动槽，新握手立即 Acquire 新证书，在途握手零中断、零读写锁竞争（`TlsCertRotation.tla`）。

---

下一章：**[第 12 章 · 四层 DDD、编译期 CQRS、`Money`、乐观锁 CAS 与事务外箱 →](ch12-ddd-cqrs-cas-outbox.md)**
