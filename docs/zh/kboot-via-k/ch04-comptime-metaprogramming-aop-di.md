# 第 4 章 · 编译期元编程、零代理 AOP 与 `@Injectable` 依赖注入引擎

传统企业级框架依靠运行时反射（JVM `Method.invoke`、CLR `Expression.Compile`）与动态字节码代理（CGLIB / Castle）实现声明式路由、AOP 和依赖注入。在硬件层面，动态代理会引入额外堆对象、污染 CPU 间接分支预测器（BTB）、破坏同类自调用，并彻底阻断编译器跨方法内联。本章拆解 KBoot 如何将这三项能力全部前移到编译期。

---

## 4.1 `const for` 编译期特化与死分支裁剪

在进入 LLVM 机器码生成之前，K 编译器会先对 `decorated<D, namespace Scope>` 与 `fields<T>` 展开 `const for`：

```k
const for <FnName, Handler, Meta> in decorated<CommandHandler, namespace kboot_commands> {
    const if Meta.name == TargetCmdName {
        return await Handler(ctx, cmd);
    }
}
```

所有不匹配的 `const if` 分支在前端即被裁剪，连死代码都不会送进优化器；匹配分支直接生成静态直调 `CALL` 指令，`.rodata` 中**零反射元数据表**，BTB **零间接跳转槽位占用**。

---

## 4.2 零代理编译期 AOP（`wrap { await next() }`）

`packages/kboot-config/kboot_config.k:1645-1673` 中的 `@Timed`、`@TimedSync`、`@AuditLog`、`@AuditLogSync` 与 `@Traced` 直接使用 K 原生 `wrap` 装饰器：

```k
decorator Timed(metric: const u8[:]) on async fn {
    wrap {
        let _timed_t0 = clock_ns();
        defer aop_record_timed(metric, _timed_t0);
        return await next();
    }
}

decorator AuditLog(action: const u8[:]) on async fn {
    wrap {
        let _audit_t0 = clock_ns();
        defer aop_record_audit(action, _audit_t0);
        return await next();
    }
}
```

在 `async fn` 上叠加多个切面时，编译器直接将逻辑织入函数体内部：
- **零代理对象、零拦截器链分配**；
- **自调用同样生效**：切面已内嵌在目标函数机器码内，同模块内部调用不会绕过拦截；
- **取消安全 + 零内核陷入计时**：`aop_record_timed` 写在 `defer` 内，`await` 中途取消照常结算；`clock_ns()` 走用户态 vDSO（~15–25 ns，无系统调用）。

---

## 4.3 编译期 `@Injectable` 依赖注入引擎剖析

K 刻意不包含类继承、`interface`/`trait` 与运行时虚表。`packages/kboot-config/kboot_config.k:1681-1990` 用三项编译期机制加一块 192 字节原子 Slab 实现了完整的依赖注入：

1. **字段类型见证绑定（Witness Binding）**：遍历 `const for <FName, A, FMeta> in decorated<Inject, T>` 时把 `out.A` 传给 `di_resolve_field(cfg, out.A, FMeta.token, di)`，编译器静态将泛型 `F` 绑定为字段 `A` 的精确具体类型；
2. **零装箱类型等价分发（`const if same<Dst, Src>`）**：
   ```k
   fn di_assign_if_same<Dst, Src>(dst: Dst&, val: Src) -> bool {
       const if same<Dst, Src> {
           dst = val;
           return true;
       }
       let _ = dst; let _ = val;
       return false;
   }
   ```
   扫描 `@Override` / `@Provide` 时，返回类型不匹配的工厂直接裁剪为 `return false;`，零装箱、零运行时 `TypeId` 哈希；
3. **四级严格优先级**：`@Override`（`kboot_overrides` 测试替身最高优）→ `@ProvideSync`（`kboot_providers`）→ `@Provide` 异步工厂（`kboot_providers`）→ 嵌套 `@Injectable`（`kboot_services`）。

---

## 4.4 `DiSession` 192 字节 Slab 与 L1 环检测（`DiGraphResolution.tla`）

循环依赖（`A -> B -> A`）会触发无限递归并撞击操作系统栈保护页（`SIGSEGV`）。`kboot_config::DiSession`（`kboot_config.k:1697-1786`）采用一块连续 **192 字节 Slab（恰好 3 条 64 字节缓存行）**：

```
Cache Line 0 [+0..+63]:   [0]=status, [8]=depth, [16]=max_depth_seen, [24]=resolved_count,
                          [32]=overrides_used, [40]=closed, [48]=active_stack[0], [56]=active_stack[1]
Cache Line 1 [+64..+127]: active_stack[2..9]   （63 位非零 FNV-1a 哈希）
Cache Line 2 [+128..+191]: active_stack[10..15] （最大深度 DI_MAX_DEPTH = 16）
```

每次递归前，`di_push_key` 用 FNV-1a 哈希键名并线性扫描 `active_stack[0..depth]`（至多 16 个 `i64`，全在 L1d 内 < 5 ns），命中环路立即置 `DI_ERR_CYCLE`（`2`），超深置 `DI_ERR_MAX_DEPTH`（`3`）；退出路径经 `defer di_pop_key(di)` 严格弹出清零。

```k
@ProvideSync("primary_db")
fn kboot_providers::make_db(cfg: const AppCfg&) -> kboot_orm::Db { ... }

@Override("primary_db") // 仅在测试编译单元出现：无侵入接管生产 Provider
fn kboot_overrides::mock_db(cfg: const AppCfg&) -> kboot_orm::Db { ... }

@Injectable("singleton")
struct kboot_services::OrderRepo {
    @Inject("primary_db") db: kboot_orm::Db = kboot_orm::Db { .. },
}

@Injectable("singleton")
struct kboot_services::OrderService {
    @Inject("primary_db") db: kboot_orm::Db = kboot_orm::Db { .. },
    @Inject("")           repo: kboot_services::OrderRepo = kboot_services::OrderRepo { .. },
}

let svc, ok = await kboot_config::di_wire<kboot_services::OrderService>(cfg);
```

`specs/tla/DiGraphResolution.tla`（272 态 PASS）穷举证明 `NoCycleAccepted`、`OverrideTakesPrecedence`、`StackBounded` 与 `StackCleanOnDone`。

---

下一章：**[第 5 章 · 无栈协程、`task_scope()` 与 `using`/`dispose()` 取消展开 →](ch05-coroutines-task-scope-unwind.md)**
