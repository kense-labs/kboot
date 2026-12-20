# `kboot-inertia`: Inertia.js v2 Protocol Kernel & Initial Hydration

> **Package**: `packages/kboot-inertia/kboot_inertia.k` (247 LOC, 100% Pure K)  
> **Role**: Full Inertia.js v2 server adapter enabling React/Vue/Svelte SPAs directly from KBoot routes — HTML hydration on first visit, JSON props on SPA navigation, and `409 Conflict` asset refresh on version mismatch.

## 1. `InertiaPage` (`root struct`) API Reference

| API | Signature | Behavior |
| :--- | :--- | :--- |
| `page_init` / `p.init` | `init(p, component, url, version) -> InertiaPage&` | Sets component name, URL, and static asset version |
| `p.with_title` | `with_title(p, title) -> InertiaPage&` | Sets initial HTML `<title>` |
| `p.prop_raw` / `prop_str` / `prop_int` / `prop_bool` | Chainable prop builders | `prop_raw` embeds pre-serialized JSON directly (zero re-encode) |
| `p.with_errors` | `with_errors(p, bag) -> InertiaPage&` | Injects `ValidationBag` errors into `props.errors` |
| `render` / `p.render_to` | `render_to(p, req, resp)` | Serves hydrated HTML, filtered JSON (`X-Inertia: true`), or `409` version mismatch |

```k
var page = InertiaPage { .. };
let _ = page.init("Console/Tenants", "/console/tenants", "v1")
    .with_title("Control Plane")
    .prop_raw("tenants", rows_json[..])
    .prop_str("region", "ap-east-1");
page.render_to(req, resp);
```

- Next: [Partial Reload Optimization](kboot-inertia-partial.html) · [Form Errors & Safe Redirects](kboot-inertia-forms.html)
