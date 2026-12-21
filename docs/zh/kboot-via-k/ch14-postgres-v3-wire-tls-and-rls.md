# 第 14 章 · 纯 K PostgreSQL v3 线协议、单 RTT 扩展查询与多租户 RLS

在异步事件循环里调用阻塞式 `libpq`（`PQexec`）会把整条 OS 工作线程钉死在网卡往返与磁盘 I/O 上，还会引入庞大的 C/OpenSSL 依赖。`kboot-orm` 在 K 非阻塞异步套接字上原生实现 PostgreSQL v3.0 线协议：把 5 条扩展查询消息压进 **1 次 `write()` 系统调用与 1 个 LAN RTT**，强制 Fail-Closed TLS 1.3，并在异步取消时彻底驱逐脏事务连接。

---

## 14.1 Fail-Closed `SSLRequest` → TLS 1.3 → SCRAM-SHA-256（`PgTlsHandshake.tla`）

```
纯 K 异步客户端                                     PostgreSQL 16 服务端
  │                                                           │
  ├── [00 00 00 08][04 D2 16 2F]  SSLRequest (8 字节) ───────►│  (协议码 1234.5679)
  │◄─ 'S' (0x53) 同意加密 / 'N' (0x4E) 拒绝 ──────────────────┤  PG_SSL_REQUIRE 下收到 'N' 立即 close()！
  │                                                           │
  │═════════════ 纯 K RFC 8446 TLS 1.3 握手 ══════════════════│  NoCleartextOnRequire
  │                                                           │
  ├── StartupMessage (0x00030000, user, database) ───────────►│
  │◄─ AuthenticationSASL ("SCRAM-SHA-256\0\0") ───────────────┤
  ├── SASLInitialResponse ('p', client-first-bare) ──────────►│
  │◄─ AuthenticationSASLContinue (r=nonce, s=salt, i=iter) ───┤
  ├── SASLResponse ('p', PBKDF2-SHA256 client-proof) ────────►│
  │◄─ AuthenticationSASLFinal (v=ServerSignature) ────────────┤  使用 checkfree fn ct_eq 双向认证！
  │◄─ ReadyForQuery ('Z', len=5, 'I' idle) ───────────────────┤
```

`kboot_orm::pg_connect_tls_async`（`packages/kboot-orm/kboot_orm.k:6773`）支持 `PG_SSL_DISABLE` / `PG_SSL_PREFER` / `PG_SSL_REQUIRE`。在 `PG_SSL_REQUIRE` 下，遇降级攻击（`'N'`）或证书校验失败立即断连，绝不明文发送任何凭据字节。

---

## 14.2 5 RTT 压缩为单系统调用单 RTT（`pg_build_extended_packed`）

机房内网单 RTT 约 `200 µs`，逐条发送 `Parse`、`Bind`、`Describe`、`Execute`、`Sync` 会白耗 `1.0 ms` 与 5 次用户态↔内核态切换。`kboot_orm::pg_build_extended_packed`（`kboot_orm.k:6965-7013`）将 5 条消息顺序打包进一块连续缓冲，**1 次 `write_async` + 1 RTT 完成全部往返**：

```
┌──────────────────────────────────────────────────────────────────────────────┐
│ 'P' | be32(len) | 0x00 (stmt) | sql_utf8 | 0x00 | be16(0 参数 OID)            │ Parse
├──────────────────────────────────────────────────────────────────────────────┤
│ 'B' | be32(len) | 0x00 | 0x00 | be16(0) | be16(nparams)                      │ Bind
│     | [be32(len_1) | bytes_1] ... [be32(len_n) | bytes_n] | be16(0)          │
├──────────────────────────────────────────────────────────────────────────────┤
│ 'D' | be32(6)   | 'P' (portal) | 0x00                                        │ Describe
├──────────────────────────────────────────────────────────────────────────────┤
│ 'E' | be32(9)   | 0x00 (portal) | be32(0 = 不限行数)                          │ Execute
├──────────────────────────────────────────────────────────────────────────────┤
│ 'S' | be32(4)                                                                │ Sync
└──────────────────────────────────────────────────────────────────────────────┘
```

线协议边界强制校验：拦截 SQL 内嵌 NUL 字节（`pg_has_nul`）、预验每个参数长度边界并封顶 `nparams <= 32767`、`pg_exec_params_async`（`kboot_orm.k:7015`）流式读响应设 **16 MiB 硬上限**防止大查询打爆 RSS。

```k
var params: u8[>..] = [];
kboot_orm::pg_params_push(params, order_id[..]);
kboot_orm::pg_params_push(params, "paid");

var rows_json: u8[>..] = [];
let nrows = await kboot_orm::pg_exec_params_async(
    conn,
    "UPDATE orders SET status = $2 WHERE id = $1 RETURNING id, status",
    params[..],
    rows_json
);
```

---

## 14.3 `PgAsyncPool` 1,088B Slab 与取消安全 `PgAsyncTxGuard`（`PgAsyncTxGuard.tla`）

`kboot_orm::PgAsyncPool`（`kboot_orm.k:6402`，1,088 字节 = 17 条缓存行）为每次借出烙上单调 `lease_gen` 拒绝迟到重复归还（`PgAsyncPool.tla`）。异步事务遭遇取消时，`PgAsyncTxGuard.dispose()`（`kboot_orm.k:7126-7142`）先尝试同步 `ROLLBACK`，若成功则保持连接可复用；若对端卡死或断连导致失败，立即置 `tx.dirty_socket = true`，经 `pg_async_lease_apply_tx` 标记 `lease.broken = true` 驱动连接池关闭驱逐，由 TCP `FIN` 触发 PostgreSQL 回滚（`CleanConnectionOnRelease`、`EvictOnDirtyRollback`）。

---

## 14.4 内核级多租户 `FORCE ROW LEVEL SECURITY`（`TenantPoolIsolation.tla`）

`kboot_orm::db_pool_bind_tenant`（`kboot_orm.k:4576`）绑定事务级 GUC（`set_config('app.org_id', ?, true)` 等），配合表级 `FORCE ROW LEVEL SECURITY` 在数据库内核层兜底隔离；归还前 `kboot_orm::db_pool_reset_session`（`kboot_orm.k:4603`）清理残余事务与会话变量（或 `DISCARD ALL`），清洗失败一律销毁连接（`NoCrossTenantLeak`）。

---

下一章：**[第 15 章 · 租约分布锁、两阶段配额预扣与代际失效 L1+L2 缓存 →](ch15-locks-quotas-and-layered-cache.md)**
