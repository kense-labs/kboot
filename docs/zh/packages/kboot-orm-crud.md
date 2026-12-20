# `kboot-orm`：编译期 CRUD、防注入 `QueryBuilder`、校验和迁移与热备

> **源码位置**：`packages/kboot-orm/kboot_orm.k`（L323–L408, L1375–L2096, L3894–L4164）  
> **核心职责**：提供零反射泛型 CRUD、防 SQL 注入的参数化流畅查询构造器 `QueryBuilder`、防篡改校验和数据库迁移，以及 SQLite 在线热备与恢复。

## 1. 编译期泛型 CRUD API

| 函数 | 签名 | 说明 |
| :--- | :--- | :--- |
| `insert_model<T>` / `db.insert` | `insert_model<T>(db, model) -> DomainError` | 插入一行；主键冲突自动映射为 `DomainError` |
| `upsert_model<T>` | `upsert_model<T>(db, model) -> DomainError` | 存在则替换，不存在则插入 |
| `update_model<T>` | `update_model<T>(db, model) -> bool, DomainError` | 按 `@PrimaryKey` 更新所有非主键列，返回是否命中记录 |
| `find_by_id<T>` | `find_by_id<T>(db, id, target&) -> bool, DomainError` | 按主键反序列化到强类型结构体 `target` |
| `find_by_id_json<T>` | `find_by_id_json<T>(db, id, out) -> bool, DomainError` | 零中间结构体，直接输出单行 JSON 对象 |
| `delete_by_id<T>` | `delete_by_id<T>(db, id) -> bool, DomainError` | 按主键删除记录 |
| `count_models<T>` | `count_models<T>(db) -> i64, DomainError` | 统计表总行数 |
| `paginate_model_json<T>` | `paginate_model_json<T>(db, order_col, desc, page, per_page, out) -> i64, DomainError` | 输出标准分页 JSON `{"items":[...],"page":1,"per_page":20,"total":...}` |

## 2. 防 SQL 注入的 `QueryBuilder`（`root struct`）

`QueryBuilder` 在执行前通过 `qb_validate` 严格校验表名（`is_safe_sql_ident`）、列列表（`is_safe_sql_col_list`）与运算符白名单（`=`、`!=`、`<>`、`<`、`<=`、`>`、`>=`、`LIKE`），所有值均走参数化绑定：

```k
var qb = QueryBuilder { .. };
var out_json: u8[>..] = [];
let total, err = qb
    .from("orders")
    .select("id, customer_email, amount_cents, status")
    .where_eq_if(status.len > 0, "status", status)
    .where_int_if(min_amount > 0, "amount_cents", ">=", min_amount)
    .where_in("status", "created,paid")
    .order_desc("amount_cents")
    .paginate_json(db, page, per_page, out_json);
```

支持流畅方法：`from`、`select`、`where`、`where_eq`、`where_int`、`where_in`、`where_if`、`where_eq_if`、`where_int_if`、`order_by`、`order_asc`、`order_desc`、`limit`、`offset`、`page`、`validate`、`build_select`、`exec_json`、`first_json`、`count`、`delete`、`paginate_json`。

## 3. 防篡改校验和迁移与在线热备

| 函数 | 签名 | 行为说明 |
| :--- | :--- | :--- |
| `run_migration` | `run_migration(db, version, name, sql) -> bool, DomainError` | 幂等执行命名迁移；已应用返回 `applied=false` |
| `run_migration_checked` | `run_migration_checked(db, version, name, sql, checksum) -> bool, DomainError` | 记录并比对 `checksum`；若历史迁移内容被篡改立即报错拒绝启动 |
| `rollback_migration` | `rollback_migration(db, version, down_sql) -> bool, DomainError` | 执行回滚 SQL 并从 `_kboot_migrations` 移除版本记录 |
| `migration_applied` | `migration_applied(db, version) -> bool` | 检查指定版本是否已执行 |
| `list_migrations_json` | `list_migrations_json(db, out) -> i64, DomainError` | 导出迁移历史列表 JSON |
| `db_backup_to_file` | `db_backup_to_file(db, dst_path) -> DomainError` | 基于 SQLite Online Backup API 零停机热备数据库快照 |
| `db_restore_from_file` | `db_restore_from_file(db, src_path) -> DomainError` | 从备份文件原子还原至当前连接 |

```k
// 单元测试：证明 run_migration_checked 拦截被篡改的历史迁移
let applied, e1 = kboot_orm::run_migration_checked(
    db, "001", "create_audit", "CREATE TABLE IF NOT EXISTS audit(id TEXT PRIMARY KEY);", "sha256:v1"
);
assert(applied && e1.is_ok());

let _, e_tamper = kboot_orm::run_migration_checked(
    db, "001", "create_audit", "CREATE TABLE IF NOT EXISTS audit(id TEXT PRIMARY KEY);", "sha256:tampered"
);
assert(!e_tamper.is_ok());
```

- 上一篇：[kboot-orm · 连接池、LRU 与 @Table](kboot-orm.html)
- 下一篇：[kboot-orm · 事务、Savepoint、CAS 与事务外箱](kboot-orm-transactions.html)
