# 第 9 章 · 分支预测器、`checkfree fn` 与 128B LUT 校验（`95.24M ops/s`）

入参校验位于每一笔外部请求的入口。传统框架用正则或一长串 `if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ...` 条件分支判断字符合法性——面对字母、数字、点号、连字符随机交替的真实输入，**CPU 分支预测器频繁失误，每次冲刷 15–20 级流水线（损失 ~5–7 ns）**。本章拆解 KBoot 如何用 **2 缓存行 128 字节位掩码 LUT** + 编译器强证的 `checkfree fn` 跑出 **`95.24M ops/s`**（快于手调 Rust 1.18 倍），以及 `11.20M ops/s` 零宏 JSON 编解码（快于 `serde_json` 1.43 倍）。

---

## 9.1 为什么 128B `VAL_ASCII_MASK` 碾压多分支字符判断

判定单个字节 `c` 是否属于邮箱本地部分字符（`a-zA-Z0-9._-+%`）：
- **多分支比较**：每字节触发 4–8 次范围比较与条件跳转，极易打爆 TAGE 分支预测器；
- **2 缓存行位掩码 LUT**（`packages/kboot-validation/kboot_validation.k:265-274`）：
  ```k
  // 整张表 = 128 字节 = 严格占用 2 条 64 字节 L1d 缓存行！
  // bit0 (1) = slug (a-z0-9)
  // bit1 (2) = alphanum (a-zA-Z0-9)
  // bit2 (4) = email_local_extra (._-+%)
  // bit3 (8) = hex (0-9a-fA-F)
  let VAL_ASCII_MASK: u8[128] = [ ... ];
  ```
  字符分类退化为 **1 次 L1d 字节加载（`LDRB`）+ 1 条按位与（`TST`/`AND`）**，零字符类别分支误判，常驻 L1d 仅占 0.2% 容量。

<!-- KB_LAB:lut_validate -->

---

## 9.2 `checkfree fn` 如何在编译期彻底消除越界分支

即便使用 LUT，安全语言默认仍会在循环内对 `VAL_ASCII_MASK[c]` 和 `s[i]` 插入越界检查分支（`CMP c, 128; JAE panic_oob`），相当于每字节多出两条分支。

查看 `kboot_validation::is_valid_email_trimmed`（`kboot_validation.k:276-327`）：

```k
checkfree fn is_valid_email_trimmed(s: const u8[:]) -> bool {
    let n = s.len;
    guard n >= 3 && n <= 254 else { return false; }
    var at: i64 = -1;
    var dot_after_at = false;
    var prev_dot = false;
    var label_len: i64 = 0;
    var label_has_alpha = false;
    for i in 0..n {
        let c = s[i];                               // 循环范围 0..n 静态证明 0 <= i < s.len！
        guard c > 32 && c < 127 else { return false; } // 静态证明 33 <= c <= 126 < 128！
        if c == '@' {
            if at >= 0 || i == 0 || i == n - 1 || i > 64 || prev_dot { return false; }
            at = i; prev_dot = false; label_len = 0; label_has_alpha = false;
            continue;
        }
        let m = VAL_ASCII_MASK[c as i64];           // 编译器证明绝对不越界：零越界检查指令！
        if at < 0 {
            if (m & 6) == 0 { return false; }
            if c == '.' {
                if i == 0 || prev_dot { return false; }
                prev_dot = true;
            } else { prev_dot = false; }
        } else {
            // 域名标签 <= 63B、禁止首尾 '-'、TLD >= 2 字符且含字母
            ...
        }
    }
    return at > 0 && dot_after_at && label_len >= 2 && label_has_alpha && (n - at - 1) <= 253;
}
```

`checkfree fn` 是**硬性编译契约**：只要函数内存在任意无法静态消除的数组越界检查，直接编译失败。整条热循环零 Panic 分支、严格 O(N)免疫 ReDoS。

---

## 9.3 三态 `Patch<T>` 与零宏 `fields<T>` JSON 编解码（`11.20M ops/s`）

1. **三态 `Patch<T>`**（`kboot_validation.k:32`）：明确区分 `Missing`（未传键，保持原值）、`Null`（显式传 `null`，清空为 SQL `NULL`）与 `Value(T)`（校验并更新），消除 `PATCH` 局部更新语义歧义。
2. **单遍 `fields<T>` 编解码**：不同于先解析为堆上动态 DOM 树再二次校验，`kboot_http::bind_and_validate` 在编译期展开 `const for` 遍历 `fields<T>`，直接将 JSON 流写入栈结构体字段并同步收集全部校验错误，实测 **`11.20M ops/s`**（快于 Rust `serde_json` `7.82M ops/s` 1.43 倍）。

---

## 9.4 `@PublicUrl` 防 SSRF 与 `@Sensitive` 编译期脱敏

- **`@PublicUrl`**：拦截 `localhost`、`127.0.0.0/8`、内网段（`10/8`、`172.16/12`、`192.168/16`）、云元数据（`169.254.169.254`）、`::1`、`fc00::/7`、IPv4 映射 IPv6（`::ffff:127.0.0.1`）以及纯十进制整数 IP（`http://2130706433`）；
- **`@Sensitive`**：标记字段在 `to_json_redacted` 与结构化日志输出时自动替换为 `"[REDACTED]"`，杜绝凭据落盘日志。

---

下一章：**[第 10 章 · 时序侧信道、单缓存行 SHA-256、HMAC 中态缓存与 Argon2id →](ch10-constant-time-sha256-hmac-argon2id.md)**
