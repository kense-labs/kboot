# 第 10 章 · 时序侧信道、单缓存行 SHA-256、HMAC 中态缓存与 Argon2id

密码学工程处在数学与芯片物理的交汇点：算法数学上无懈可击，但热循环里多出一条早退分支就会被时序侧信道击穿；反过来，口令派生函数如果工作集太小、刚好塞进 L2 缓存，就会被 GPU 显卡以每秒十亿次暴力破解。本章剖析 `packages/kboot-auth/kboot_auth.k` 中四套纯 K 密码学内核——涵盖 `3,485 MB/s` SHA-256、`26.74M iter/s` PBKDF2 与 `19 MiB` 内存困难型 Argon2id。

---

## 10.1 CPU 时序侧信道与无分支 `checkfree fn ct_eq`

常规字节比较（`a == b`）在首个不相等字节处提前返回。哪怕 2 纳秒的分支延迟差，在局域网内统计数千次样本也能被还原，令攻击者逐字节伪造 HMAC 标签。

```k
// packages/kboot-auth/kboot_auth.k:20-27
checkfree fn ct_eq(a: const u8[:], b: const u8[:]) -> bool {
    guard a.len == b.len else { return false; }
    var diff: u8 = 0;
    for i in 0..a.len {
        diff |= a[i] ^ b[i];
    }
    return diff == 0;
}
```

直达 CPU 执行单元的三重硬件保障：
- **零依赖密钥的控制流**：全程使用纯数据流 ALU 指令（`LDRB`、`EOR`、`ORR`）跑满 `a.len` 次；
- **零越界检查分支**：`checkfree fn` 强迫编译器静态消除循环内所有 `CMP`/`JAE` 越界分支；
- **零密钥寻址访存**：访存地址仅依赖公开循环计数 `i`，免疫 L1d Flush+Reload 缓存侧信道。

---

## 10.2 单缓存行 16 字滑动窗口 SHA-256（`3,485 MB/s`）

教科书式 SHA-256 实现会分配 64 字消息扩展数组 `w: u32[64]`（**256 字节 = 4 条缓存行**），引发寄存器溢出与 4 行 L1d 流量。

`kboot_auth::sha256_compress_words`（`packages/kboot-auth/kboot_auth.k:83-124`）彻底砍掉 `w[64]`，改用 **16 字环形滑动窗口（`w: u32[16]` = 64 字节 = 恰好 1 条 CPU 缓存行）**，并将 8 个状态字 `a..h` 全程钉死在 CPU 通用寄存器中：

```k
// 16 字滑动窗口纯 K SHA-256（64B = 单缓存行，a..h 常驻寄存器）
fn sha256_compress_words(st_h: u32[8]&, w: u32[16]&) {
    var a = st_h[0]; var b = st_h[1]; var c = st_h[2]; var d = st_h[3];
    var e = st_h[4]; var f = st_h[5]; var g = st_h[6]; var h = st_h[7];
    var i: i64 = 0;
    while i < 16 { ... i += 1; }
    while i < 64 {
        let idx = i & 15;
        let w15 = w[(i + 1) & 15];
        let w2  = w[(i + 14) & 15];
        let sig0 = rotr(w15, 7) ^ rotr(w15, 18) ^ (w15 >> 3);
        let sig1 = rotr(w2, 17) ^ rotr(w2, 19) ^ (w2 >> 10);
        let wi = w[idx] + sig0 + w[(i + 9) & 15] + sig1;
        w[idx] = wi;
        let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
        let ch = (e & f) ^ ((~e) & g);
        let t1 = h + s1 + ch + SHA256_K[i] + wi;
        let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
        let maj = (a & b) ^ (a & c) ^ (b & c);
        h = g; g = f; f = e; e = d + t1;
        d = c; c = b; b = a; a = t1 + s0 + maj;
        i += 1;
    }
    st_h[0] += a; st_h[1] += b; st_h[2] += c; st_h[3] += d;
    st_h[4] += e; st_h[5] += f; st_h[6] += g; st_h[7] += h;
}
```

配合 `-O3 --lto --cpu=native`，`rotr(x, k)` 直接降级为单周期硬件循环右移指令（ARM64 `ROR` / x86-64 `RORX`），实测 64 KB 流式吞吐 **`3,485 MB/s`**、4 KB 块 **`3,505 MB/s`**（超越 `ring` ARMv8 汇编实现 `3,433 MB/s`）。

---

## 10.3 64 槽 HMAC 中态缓存（`4.39M ops/s` JWT 与 `26.74M iter/s` PBKDF2）

标准 `HMAC-SHA256(K, msg)` 每次都要先压缩两块 64 字节密钥填充块（`K' ^ ipad` 与 `K' ^ opad`），占典型 180 字节 JWT 计算量的约 40%；在 5,000 轮 PBKDF2 中更会浪费 10,000 次完全重复的密钥块压缩。

`kboot_auth::hmac_sha256_cached_ctx`（`kboot_auth.k:306`）在 64 槽表中缓存预计算好的 32 字节 `(ipad_h, opad_h)` 中态，配合 `sha256_compress_mid_u32x8`（`kboot_auth.k:189`）：
- **`jwt_sign_verify`**：**`4.39M ops/s`**（快于 Rust `ring + base64` `3.65M ops/s` 1.20 倍）；
- **`pbkdf2_5k`**：**`26.74M iter/s`**（快于 Rust `ring 0.17` `13.70M iter/s` 1.95 倍）；
- 密钥轮换时调用 `kboot_auth::hmac_cache_evict(old_key)` 立刻擦除旧中态。

---

## 10.4 内存困难型物理：为何 Argon2id 刻意击穿 L2/L3 缓存

全书其他所有模块都在拼命往 L1/L2 缓存里塞，唯独口令哈希（`kboot_auth::password_hash_argon2id`，`kboot_auth.k:1974`）必须**反其道而行之**：
- 现代 GPU 拥有上万个计算核心，纯算力哈希（SHA-256 / PBKDF2）极易被大规模并行爆破；
- 但 GPU 单流处理器 SRAM 极小（~128 KiB），高度受限于显存带宽；
- KBoot 默认采用 OWASP #1 推荐参数（`mem_kib = 19456` = **19 MiB**、`iterations = 2`、`parallelism = 1`、16 字节 OS CSPRNG 盐），**刻意溢出 L1（64 KiB）与 L2（1–4 MiB）缓存**，把破解吞吐死死锁死在 DRAM 带宽延迟上；
- Argon2id 第一遍用数据无关寻址防 L1 缓存侧信道，第二遍切数据相关寻址防时空权衡 ASIC 攻击。登录路径结合 `password_verify_auto`（Fail-Closed 兼容 `$argon2*` 与旧 `pbkdf2_sha256$`）与 `password_needs_rehash` 即可零停机平滑升级存量用户密码。

---

下一章：**[第 11 章 · 加固 JWT 声明解析、TOTP 防重放、JWKS 墓碑与 TLS 1.3 双缓冲 →](ch11-hardened-jwt-totp-jwks-tls13.md)**
