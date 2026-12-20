# `kboot-orm`: Compile-Time CRUD, `QueryBuilder`, Checksummed Migrations & Backup

> **Source**: `packages/kboot-orm/kboot_orm.k` (L323–L408, L1375–L2096, L3894–L4164)  
> **Role**: Zero-reflection generic CRUD, SQL-injection-hardened `QueryBuilder`, tamper-detecting migrations, and zero-downtime SQLite online backups.

## 1. Compile-Time CRUD & Migration Reference

| API | Signature | Behavior |
| :--- | :--- | :--- |
| `insert_model<T>` / `db.insert` | `insert_model<T>(db, model) -> DomainError` | Insert row derived from `@Table` / `@Column` |
| `upsert_model<T>` / `update_model<T>` | `update_model<T>(db, model) -> bool, DomainError` | Upsert or update non-PK columns by `@PrimaryKey` |
| `find_by_id<T>` / `find_by_id_json<T>` | `find_by_id_json<T>(db, id, out&) -> bool, DomainError` | Hydrate struct or stream JSON directly |
| `delete_by_id<T>` / `count_models<T>` | `count_models<T>(db) -> i64, DomainError` | Delete by PK or count rows |
| `paginate_model_json<T>` | `paginate_model_json<T>(db, order_col, desc, page, per_page, out&) -> i64, DomainError` | Returns `{"items":[...],"page":...,"per_page":...,"total":...}` |
| `run_migration` / `run_migration_checked` | `run_migration_checked(db, ver, name, sql, checksum) -> bool, DomainError` | Rejects startup if an applied migration's checksum changed |
| `rollback_migration` / `list_migrations_json` | `rollback_migration(db, ver, down_sql) -> bool, DomainError` | Rollback and inspect `_kboot_migrations` |
| `db_backup_to_file` / `db_restore_from_file` | `db_backup_to_file(db, dst_path) -> DomainError` | Live SQLite Online Backup API snapshot & restore |

## 2. Injection-Safe `QueryBuilder` (`root struct`)

`qb_validate` checks table names, column lists, and operator allowlists (`=`, `!=`, `<>`, `<`, `<=`, `>`, `>=`, `LIKE`) before binding all values as parameters:

```k
var qb = QueryBuilder { .. };
var rows: u8[>..] = [];
let total, err = qb
    .from("orders")
    .select("id, customer_email, amount_cents")
    .where_eq_if(status.len > 0, "status", status)
    .where_int_if(min_cents > 0, "amount_cents", ">=", min_cents)
    .where_in("status", "created,paid")
    .order_desc("amount_cents")
    .paginate_json(db, 1, 20, rows);
```

- Previous: [Pool & @Table](kboot-orm.html) · Next: [Transactions, CAS & Outbox](kboot-orm-transactions.html)
