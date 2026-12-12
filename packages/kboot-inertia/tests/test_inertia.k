import std;
import kboot_inertia from "..";
import kboot_http;

fn main() {
    var page = kboot_inertia::InertiaPage { .. };
    kboot_inertia::page_init(page, "Workspaces/Show", "/ws/kense-hq", "v2026.12");
    kboot_inertia::page_prop_str(page, "name", "Kense HQ");
    kboot_inertia::page_prop_int(page, "onlineAgents", 5);
    kboot_inertia::page_prop_raw(page, "errors", "{}");

    // 1. Standard browser GET -> HTML shell with escaped data-page
    var req1 = kboot_http::Request { .. };
    var resp1 = kboot_http::Response { .. };
    kboot_inertia::render(req1, resp1, page);
    assert(resp1.status == 200);
    assert(find(resp1.body, "data-page=\"") >= 0);
    assert(find(resp1.body, "Workspaces/Show") >= 0);

    // 2. X-Inertia JSON request with matching version & partial reload!
    var req2 = kboot_http::Request { .. };
    req2.headers.push(kboot_http::HeaderKV { name: "X-Inertia", value: "true" });
    req2.headers.push(kboot_http::HeaderKV { name: "X-Inertia-Version", value: "v2026.12" });
    req2.headers.push(kboot_http::HeaderKV { name: "X-Inertia-Partial-Component", value: "Workspaces/Show" });
    req2.headers.push(kboot_http::HeaderKV { name: "X-Inertia-Partial-Data", value: "onlineAgents" });
    var resp2 = kboot_http::Response { .. };
    kboot_inertia::render(req2, resp2, page);
    assert(resp2.status == 200);
    assert(find(resp2.body, "\"onlineAgents\":5") >= 0);
    assert(find(resp2.body, "\"name\"") < 0); // filtered out by partial reload!

    // 3. Stale asset version -> 409 Conflict with X-Inertia-Location
    var req3 = kboot_http::Request { .. };
    req3.headers.push(kboot_http::HeaderKV { name: "X-Inertia", value: "true" });
    req3.headers.push(kboot_http::HeaderKV { name: "X-Inertia-Version", value: "v2026.01" });
    var resp3 = kboot_http::Response { .. };
    kboot_inertia::render(req3, resp3, page);
    assert(resp3.status == 409);

    print("kboot_inertia tests passed");
}
