# `kboot-validation`: `@Sensitive` Redaction & `@PublicUrl` SSRF Defense

> **Source**: `packages/kboot-validation/kboot_validation.k` (L206–L275, L398–L549, L618–L646)  
> **Role**: Hardens trust boundaries against SSRF (`@PublicUrl` / `is_safe_public_url`) and credential leakage in logs/responses (`@Sensitive` + `@JsonIgnore` + `format_safe_json`).

## 1. `@PublicUrl` SSRF Blocking Rules

`is_safe_public_url(raw)` rejects:
- Non-`http://`/`https://` schemes (`file://`, `gopher://`, `javascript:`)
- Control characters (`< 0x20`) and `user@host` authority spoofing
- Loopback (`localhost`, `*.localhost`, `127.0.0.0/8`, `0.0.0.0/8`, `::1`, `[::]`)
- Private RFC1918 & CGNAT ranges (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `100.64.0.0/10`)
- Cloud metadata & link-local (`169.254.0.0/16`, `fe80::/10`, `fc00::/7`)
- Obfuscated IPs (`looks_like_obfuscated_ip`: decimal `2130706433`, hex `0x7f000001`, octal `0177.0.0.1`, IPv4-mapped IPv6 `::ffff:127.0.0.1`)

## 2. `@Sensitive` + `@JsonIgnore` Audit Serialization

```k
var audit_json: u8[>..] = [];
kboot_validation::format_safe_json(input_dto, audit_json);
// Every @Sensitive field becomes "[REDACTED]" in audit_json; @JsonIgnore omits it from to_json()
assert(find(audit_json, "[REDACTED]") >= 0);
```

- Previous: [Patch<T> & Zero-Macro JSON](kboot-validation-patch-json.html) · Example: [examples/saas_console/](../../examples/saas_console/tests/test_saas_console.k.html)
