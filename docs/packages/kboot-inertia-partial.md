# `kboot-inertia`: Partial Prop Reloads (`Only` / `Except`) & Bandwidth Optimization

> **Source**: `packages/kboot-inertia/kboot_inertia.k` (L90–L160)  
> **Role**: Implements Inertia v2 `X-Inertia-Partial-Component`, `X-Inertia-Partial-Data`, and `X-Inertia-Partial-Except` prop filtering with automatic `Vary: X-Inertia` cache isolation.

## 1. Filtering Semantics

1. Partial filtering activates **only** when `X-Inertia-Partial-Component` matches `p.component`.
2. `X-Inertia-Partial-Data` (allowlist) serializes only listed prop keys; `X-Inertia-Partial-Except` (Inertia v2 denylist) omits listed keys and takes precedence if both headers appear.
3. Handlers can check `kboot_inertia::in_partial_list(req.header("X-Inertia-Partial-Data"), "tasks")` before executing heavy SQL queries to skip unrequested DB work completely!

```k
var req = Request { method: "GET", path: "/console/tenants", .. };
req.headers.push(kboot_http::HeaderKV { name: "X-Inertia", value: "true" });
req.headers.push(kboot_http::HeaderKV { name: "X-Inertia-Version", value: "v1" });
req.headers.push(kboot_http::HeaderKV { name: "X-Inertia-Partial-Component", value: "Console/Tenants" });
req.headers.push(kboot_http::HeaderKV { name: "X-Inertia-Partial-Data", value: "total" });
```

- Previous: [Inertia v2 Protocol](kboot-inertia.html) · Next: [Form Errors & Safe Redirects](kboot-inertia-forms.html)
