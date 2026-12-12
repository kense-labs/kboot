import std;
import kboot_validation from "..";

struct CreateWorkspaceInput {
    @kboot_validation::Required
    @kboot_validation::MinLen(3)
    @kboot_validation::MaxLen(32)
    name: u8[..63] = "",

    @kboot_validation::Required
    @kboot_validation::Slug
    slug: u8[..63] = "",

    @kboot_validation::Email
    owner_email: u8[..127] = "",

    @kboot_validation::OneOf("workspace_token,firebase,hybrid")
    auth_mode: u8[..31] = "workspace_token",

    @kboot_validation::Range(1, 500)
    max_agents: i64 = 10,

    @kboot_validation::PublicUrl
    webhook_url: u8[..127] = "",

    @kboot_validation::Sensitive
    api_secret: u8[..63] = "",
}

fn main() {
    // 1. Valid input passes
    let good = CreateWorkspaceInput {
        name: "KSpace Core",
        slug: "kspace-core",
        owner_email: "roy@kense.ai",
        auth_mode: "hybrid",
        max_agents: 25,
        webhook_url: "https://hooks.kense.ai/events",
        api_secret: "ks_super_secret_999",
    };
    var bag = kboot_validation::ValidationBag { .. };
    assert(kboot_validation::validate(good, bag));
    assert(kboot_validation::bag_ok(bag));

    // 2. Sensitive field is automatically redacted from safe JSON logs!
    var safe_log: u8[>..] = [];
    kboot_validation::format_safe_json(good, safe_log);
    assert(find(safe_log, "ks_super_secret_999") < 0);
    assert(find(safe_log, "\"api_secret\":\"[REDACTED]\"") >= 0);
    assert(find(safe_log, "\"slug\":\"kspace-core\"") >= 0);

    // 3. Invalid input collects structured errors for every failed rule
    let bad = CreateWorkspaceInput {
        name: "ab",
        slug: "-bad--slug",
        owner_email: "bad-email",
        auth_mode: "unknown",
        max_agents: 999,
        webhook_url: "http://127.0.0.1:8000/internal",
        api_secret: "x",
    };
    assert(!kboot_validation::validate(bad, bag));
    assert(bag.errors.len == 6);

    var err422: u8[>..] = [];
    kboot_validation::bag_format_422_json(bag, err422);
    assert(find(err422, "\"code\":422") >= 0);
    assert(find(err422, "\"rule\":\"min_len\"") >= 0);
    assert(find(err422, "\"rule\":\"public_url\"") >= 0);

    // 4. Tri-state Patch<T>
    let p_miss: kboot_validation::Patch<i64> = kboot_validation::Patch<i64>.Missing;
    let p_null: kboot_validation::Patch<i64> = kboot_validation::Patch<i64>.Null;
    let p_val: kboot_validation::Patch<i64> = kboot_validation::Patch<i64>.Present { value: 7 };
    assert(kboot_validation::patch_is_missing(p_miss));
    assert(kboot_validation::patch_is_null(p_null));
    assert(kboot_validation::patch_is_present(p_val));

    // 5. SSRF URL guard
    assert(kboot_validation::is_safe_public_url("https://kense.ai/hook"));
    assert(!kboot_validation::is_safe_public_url("http://169.254.169.254/latest/meta-data"));
    assert(!kboot_validation::is_safe_public_url("http://172.16.0.1/admin"));
    assert(!kboot_validation::is_safe_public_url("file:///etc/passwd"));
    print("kboot_validation tests passed");
}
