import std;
import kboot_ddd from "..";

@kboot_ddd::BoundedContext("billing", "1.0.0")
struct BillingContext {
    id: i64 = 0,
}

@kboot_ddd::Aggregate("Invoice", "billing")
struct Invoice {
    meta: kboot_ddd::AggregateMeta,
    total: kboot_ddd::Money,
}

@kboot_ddd::EventListener("invoice.paid")
fn on_invoice_paid(payload: const u8[:]) -> i64 {
    return payload.len;
}

@kboot_ddd::CommandHandler("PayInvoice")
fn handle_pay_invoice(amount: i64) -> i64 {
    return amount;
}

fn test_value_objects() {
    let eid = kboot_ddd::entity_id_new("ws");
    assert(starts_with(eid.raw[..], "ws_"));
    assert(eid.raw.len == 39);

    let parsed, ok1 = kboot_ddd::entity_id_from("ws_abc-123");
    assert(ok1 && parsed.raw[..] == "ws_abc-123");
    let _, bad1 = kboot_ddd::entity_id_from("bad id!");
    assert(!bad1);

    let em, ok_em = kboot_ddd::email_parse("  Roy@Kense.AI ");
    assert(ok_em && em.value[..] == "roy@kense.ai");
    let _, bad_em = kboot_ddd::email_parse("not-an-email");
    assert(!bad_em);

    let sl, ok_sl = kboot_ddd::slug_parse("KSpace-Core_1");
    assert(ok_sl && sl.value[..] == "kspace-core_1");
    let _, bad_sl = kboot_ddd::slug_parse("-bad--slug");
    assert(!bad_sl);

    let m1, mok1 = kboot_ddd::money_new(1500, "USD");
    let m2, mok2 = kboot_ddd::money_new(500, "USD");
    let m3, mok3 = kboot_ddd::money_new(100, "EUR");
    assert(mok1 && mok2 && mok3);
    let sum, e1 = kboot_ddd::money_add(m1, m2);
    assert(!kboot_ddd::is_err(e1) && sum.amount_minor == 2000);
    let _, e2 = kboot_ddd::money_add(m1, m3);
    assert(kboot_ddd::is_err(e2) && kboot_ddd::error_http_status(e2) == 422);
}

fn test_aggregate_events_and_uow() {
    var inv = Invoice {
        meta: kboot_ddd::aggregate_create("inv"),
        total: kboot_ddd::Money { amount_minor: 9900, currency: "USD" },
    };
    assert(inv.meta.version == 1);
    assert(!kboot_ddd::is_err(kboot_ddd::aggregate_check_optimistic(inv.meta, 0)));
    assert(kboot_ddd::is_err(kboot_ddd::aggregate_check_optimistic(inv.meta, 2)));

    let ctx = kboot_ddd::correlation_new("human", "roy@kense.ai", "ws_1");
    var events = kboot_ddd::EventCollector { .. };
    kboot_ddd::aggregate_touch(inv.meta);
    let _ = kboot_ddd::collector_record(events, "invoice.paid", "Invoice", inv.meta, ctx, "{\"amount\":9900}");
    assert(events.records.len == 1);

    var json_out: u8[>..] = [];
    kboot_ddd::format_domain_event_json(events, 0, json_out);
    assert(find(json_out, "\"event_type\":\"invoice.paid\"") >= 0);
    assert(find(json_out, "\"amount\":9900") >= 0);

    var uow = kboot_ddd::UnitOfWork { .. };
    assert(!kboot_ddd::is_err(kboot_ddd::uow_begin(uow)));
    assert(!kboot_ddd::is_err(kboot_ddd::uow_mark_dirty(uow)));
    assert(!kboot_ddd::is_err(kboot_ddd::uow_stage_events(uow, events)));
    assert(events.records.len == 0);
    assert(uow.outbox_records.len == 1);
    assert(!kboot_ddd::is_err(kboot_ddd::uow_commit(uow)));

    // Verify compile-time decorator discovery over DDD annotations
    let bc = decorator_metadata<kboot_ddd::BoundedContext, BillingContext>();
    assert(bc.name == "billing" && bc.version == "1.0.0");
    let agg = decorator_metadata<kboot_ddd::Aggregate, Invoice>();
    assert(agg.name == "Invoice" && agg.context == "billing");

    var dispatched: i64 = 0;
    const for <N, F, M> in decorated<kboot_ddd::EventListener, namespace ::> {
        if M.event_name == "invoice.paid" {
            dispatched += F(kboot_ddd::uow_outbox_payload(uow, 0));
        }
    }
    assert(dispatched == 15);

    var cmd_res: i64 = 0;
    const for <N, F, M> in decorated<kboot_ddd::CommandHandler, namespace ::> {
        if M.command == "PayInvoice" {
            cmd_res = F(42);
        }
    }
    assert(cmd_res == 42);
}

fn test_specifications_and_errors() {
    let s1 = kboot_ddd::spec_ok();
    let s2 = kboot_ddd::spec_fail("insufficient funds");
    assert(!kboot_ddd::spec_and(s1, s2).satisfied);
    assert(kboot_ddd::spec_or(s1, s2).satisfied);
    assert(!kboot_ddd::spec_not(s1, "must not hold").satisfied);

    var out: u8[>..] = [];
    let e = kboot_ddd::err_validation("email", "must be valid");
    kboot_ddd::format_error_json(e, out);
    assert(find(out, "\"status\":422") >= 0);
    assert(find(out, "\"field\":\"email\"") >= 0);
}

fn main() {
    test_value_objects();
    test_aggregate_events_and_uow();
    test_specifications_and_errors();
    print("kboot_ddd tests passed");
}
