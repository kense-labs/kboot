# `kboot-inertia`: Form Validation Errors, XSS Escaping & Safe Redirects

> **Source**: `packages/kboot-inertia/kboot_inertia.k` (L70–L123, L161–L209)  
> **Role**: Bridges `kboot-validation`'s `ValidationBag` into Inertia `props.errors` and enforces built-in XSS attribute escaping and Open Redirect protection.

## 1. Dual API / Inertia Validation Error Pattern

```k
var bag = ValidationBag { .. };
if !kboot_validation::bind_validate_json(req.body[..], input, bag) {
    if req.header("X-Inertia") == "true" {
        var page = InertiaPage { .. };
        let _ = page.init("Console/Tenants", "/console/tenants", "v1").with_errors(bag);
        page.render_to(req, resp);
    } else {
        var out: u8[>..] = [];
        bag.format_422_json(out);
        let _ = resp.json(422, out[..]);
    }
    return;
}
```

## 2. Built-In Security Guards

- **`is_safe_inertia_location(url)`**: Allows only single-leading-slash relative paths (`/console/tenants`); blocks `//evil.com`, `https://evil.com`, `javascript:`, and CR/LF control bytes on `409` `X-Inertia-Location` redirects.
- **`html_escape_attr(src, out&)`**: Escapes `&`, `"`, `'`, `<`, `>` inside `data-page="..."` on initial HTML hydration to prevent reflected/stored XSS.

- Previous: [Partial Reload Optimization](kboot-inertia-partial.html) · Example: [examples/saas_console/](../../examples/saas_console/tests/test_saas_console.k.html)
