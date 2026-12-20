# `kboot-validation`：13 个编译期字段装饰器、128B LUT 与 `ValidationBag`

> **所属子包**：`packages/kboot-validation/kboot_validation.k`（1,120 行，100% Pure K）  
> **核心职责**：利用编译期 `fields<T>` 与 128 字节 ASCII 查找表（LUT）提供零正则、零回溯、零反射的结构体字段校验，并通过 `ValidationBag` 一次性收集全部错误输出标准 HTTP `422` JSON。

## 1. 13 个编译期字段装饰器一览

全部通过 `import kboot.prelude;` 无前缀可用：

| 装饰器 | 签名 | 作用与错误码 |
| :--- | :--- | :--- |
| `@Required` | `@Required` | 字符串去除首尾空白后非空 |
| `@MinLen` / `@MaxLen` | `@MinLen(3)` / `@MaxLen(80)` | 字符串字节长度下限/上限 |
| `@Range` | `@Range(1, 100000)` | 整数闭区间 `[min, max]` |
| `@Email` | `@Email` | 128B LUT 合法邮箱格式（拒绝空白、控制字符与非法域名段） |
| `@Slug` | `@Slug` | 仅限 `[a-z0-9-]`，禁止首尾 `-` 或连续 `--` |
| `@Uuid` | `@Uuid` | 严格 36 字符标准 UUID `8-4-4-4-12` 十六进制格式 |
| `@AlphaNum` | `@AlphaNum` | 仅限 ASCII 字母与数字 |
| `@OneOf` | `@OneOf("todo,doing,done")` | 值必须匹配逗号分隔白名单之一 |
| `@PublicUrl` | `@PublicUrl` | 严格防 SSRF 公网 `http://` / `https://` 校验 |
| `@Sensitive` | `@Sensitive` | `format_safe_json` 审计序列化时自动替换为 `"[REDACTED]"` |
| `@JsonName` | `@JsonName("customerEmail")` | 指定 JSON 编解码的驼峰/自定义字段别名 |
| `@JsonIgnore` | `@JsonIgnore` | `to_json` / `from_json` 彻底跳过该字段 |

## 2. `ValidationBag`（`root struct`）与校验 API

| 函数 / 流畅方法 | 签名 | 说明 |
| :--- | :--- | :--- |
| `validate<T>` / `bag.validate_dto` | `validate<T>(input, bag&) -> bool` | 编译期遍历 `T` 所有字段装饰器，收集**全部**错误（不遇错即停） |
| `bind_validate_json<T>` | `bind_validate_json<T>(src, target&, bag&) -> bool` | 一步执行 `from_json` + `validate` |
| `bag.add` / `bag.check` | `check(bag, cond, field, rule, msg) -> ValidationBag&` | 追加自定义跨字段业务校验规则（如 `end_date > start_date`） |
| `bag.check_required` / `check_min_len` / `check_max_len` / `check_range` / `check_email` / `check_slug` / `check_public_url` | 链式返回 `ValidationBag&` | 手工命令式组合校验助手 |
| `bag.ok()` / `bag.clear()` | `ok(bag) -> bool` | 检查是否 0 错误 / 重置复用 |
| `bag.format_422_json(out)` | `format_422_json(bag, out)` | 渲染标准 422 JSON：`{"error":"validation_failed","fields":[{"field":"...","rule":"...","message":"..."}]}` |
| `bag.to_error()` | `to_error(bag) -> DomainError` | 转为领域 `Validation` 错误 |

## 3. 完整 DTO 声明与跨字段自定义校验示例

```k
struct CreateInvoiceInput {
    @Required @Email @JsonName("customerEmail")
    customer_email: u8[..127] = "",

    @Range(1, 100000000) @JsonName("amountCents")
    amount_cents: i64 = 0,

    @Range(0, 100000000) @JsonName("discountCents")
    discount_cents: i64 = 0,
}

fn validate_invoice(raw_json: const u8[:], dto: CreateInvoiceInput&, bag: ValidationBag&) -> bool {
    if !kboot_validation::bind_validate_json(raw_json, dto, bag) { return false; }
    // 叠加跨字段规则：折扣不得超过总金额
    let _ = bag.check(
        dto.discount_cents <= dto.amount_cents,
        "discount_cents", "lte_amount", "discount cannot exceed amount"
    );
    return bag.ok();
}
```

- 下一篇：[kboot-validation · 三态 Patch<T>、零宏 JSON 与 Schema](kboot-validation-patch-json.html) · [kboot-validation · @Sensitive 与 @PublicUrl 防 SSRF](kboot-validation-security.html)
- 教材配套：[第 2 章 · HTTP 路由、鉴权与 128B LUT 校验](../tutorial/ch02-http-validation.html)
