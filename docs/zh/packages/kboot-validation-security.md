# `kboot-validation`：`@Sensitive` 审计脱敏与 `@PublicUrl` 纵深防 SSRF

> **源码位置**：`packages/kboot-validation/kboot_validation.k`（L206–L275, L398–L549, L618–L646）  
> **核心职责**：在数据进入和离开系统边界的第一时间消除两类 OWASP Top 10 高危漏洞——敏感字段意外打入日志/响应（`@Sensitive` + `@JsonIgnore`）以及用户提交 Webhook URL 引发的服务器端请求伪造 SSRF（`@PublicUrl` / `is_safe_public_url`）。

## 1. `@PublicUrl` 纵深防 SSRF 检查链

凡是接受用户输入并由后端发起出站 HTTP 请求的字段（Webhook 回调地址、头像拉取地址、OAuth Redirect URI），一律标注 `@PublicUrl` 或在更新逻辑中调用 `kboot_validation::is_safe_public_url(raw)`：

| 攻击向量 | 拦截机制 | 示例输入（全部返回 `false`） |
| :--- | :--- | :--- |
| **危险协议** | 仅允许 `http://` 与 `https://`（大小写折叠） | `file:///etc/passwd`、`gopher://127.0.0.1:6379/`、`javascript:alert(1)` |
| **控制字符与 UserInfo 欺骗** | 拒绝 `< 0x20` 控制字节与 `user@host` 凭证段 | `https://evil.com@127.0.0.1/`、`https://a.com\r\nX-Inject: 1` |
| **本地回环与未指定地址** | 拦截 `localhost`、`*.localhost`、`127.0.0.0/8`、`0.0.0.0/8`、`::1`、`[::]` | `http://127.0.0.1:8080/admin`、`http://[::1]/` |
| **RFC1918 私网与 CGNAT** | 拦截 `10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16`、`100.64.0.0/10` | `http://10.0.0.5/internal`、`http://192.168.1.1/` |
| **云厂商元数据端点** | 拦截链路本地 `169.254.0.0/16` 与 `fe80::/10` / `fc00::/7` | `http://169.254.169.254/latest/meta-data/iam/` |
| **混淆 IP 绕过** | `looks_like_obfuscated_ip` 拦截十进制、十六进制、八进制与缩写 IPv4 及 IPv4-mapped IPv6 | `http://2130706433/`、`http://0x7f000001/`、`http://0177.0.0.1/`、`http://[::ffff:127.0.0.1]/` |

> **纵深防御提示**：`@PublicUrl` 拦截所有字面内网与混淆地址；若需防御 DNS Rebinding（攻击者域名先解析公网 IP、TTL=0 后改解析 `127.0.0.1`），应在真正发起出站 TCP 连接前对解析后的目标 IP 再做一次私网检查。

## 2. `@Sensitive` + `@JsonIgnore` + `format_safe_json`

| 机制 | 触发时机 | 行为 |
| :--- | :--- | :--- |
| `@Sensitive` | 调用 `kboot_validation::format_safe_json(dto, out)` | 保留键名，把值强制替换为 `"[REDACTED]"`，适合写入审计表或结构化日志 |
| `@JsonIgnore` | 调用 `kboot_validation::to_json(dto, out)` | 彻底不输出该字段，防止数据库模型序列化响应时误泄密码哈希或私钥 |

```k
struct ProvisionInput {
    @Required @Slug slug: u8[..63] = "",
    @PublicUrl webhook_url: u8[..255] = "",
    @Sensitive @JsonIgnore secret_token: u8[..127] = "",
}

var in_dto = ProvisionInput {
    slug: "acme",
    webhook_url: "https://hooks.acme.example/v1",
    secret_token: "sk_live_top_secret",
};
var audit_json: u8[>..] = [];
kboot_validation::format_safe_json(in_dto, audit_json);
// audit_json => {"slug":"acme","webhook_url":"https://hooks.acme.example/v1","secret_token":"[REDACTED]"}
assert(find(audit_json, "sk_live_top_secret") < 0 && find(audit_json, "[REDACTED]") >= 0);
```

- 上一篇：[kboot-validation · 三态 Patch<T> 与零宏 JSON](kboot-validation-patch-json.html)
- 实战项目：[examples/saas_console/](../../../examples/saas_console/tests/test_saas_console.k.html)
