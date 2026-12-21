# 交互式原理实验室（KBoot, Byte by Byte）

借鉴 [K 语言图解内存字节布局（Byte by Byte）](https://kense-labs.github.io/klang/docs/zh/byte_by_byte.html) 的克制 KUI 交互风格，本实验室提供 **6 套零依赖实时硬件与协议模拟器**，让你直接动手点按、输入真实负载并观察 KBoot 的缓存行、CPU 寄存器、协程守卫栈、128B 位掩码表、TLA+ 租约围栏以及 K 原生三阶段数学证明门禁如何运转。

---

## 1. 64 字节缓存行与跨核伪共享（`pool_create_raw`）

切换 **KBoot `(wid + 1) * 64` 步长隔离** vs **朴素紧邻 8B 排布**，点击「4 核原子并发」实时观察 MESI 状态跃迁（`M / E / I`）与跨核 RFO 失效风暴（详见 [《KBoot via K》第 2 章](kboot-via-k/ch02-memory-hierarchy-cache-lines.md)）：

<!-- KB_LAB:cache_line -->

---

## 2. Prefix8 单指令 64 位寄存器路由匹配（`80.13M ops/s`）

在输入框中键入任意 HTTP 路径或点击预设按钮，查看前 8 字节如何打包进单个小端 `u64` 寄存器并在 **1 条 `CMP` 指令**内直接筛掉不匹配路由（详见 [《KBoot via K》第 7 章](kboot-via-k/ch07-prefix8-routing-and-guards.md)）：

<!-- KB_LAB:prefix8 -->

---

## 3. 无栈协程取消与 LIFO `using` / `dispose()` 栈展开

在正常提交、PostgreSQL `await` 取消与下游 RPC 超时取消三种场景之间切换，验证 `AsyncTaskCancelDispose.tla` 所保证的**严格逆序释放、未提交事务必回滚与零资源泄漏**（详见 [《KBoot via K》第 5 章](kboot-via-k/ch05-coroutines-task-scope-unwind.md)）：

<!-- KB_LAB:coroutine_unwind -->

---

## 4. 无分支 128B ASCII 位掩码 LUT 校验器（`checkfree fn`）

键入任意字符串或点击「注入非法字符」，点按「逐字节扫描」观察 `VAL_ASCII_MASK[128]`（严格占满 2 条 L1d 缓存行）如何在**零越界检查、零范围分支**下完成 `@Email`、`@Slug`、`@Uuid` 与 `is_safe_sql_ident` 校验（详见 [《KBoot via K》第 9 章](kboot-via-k/ch09-branchless-lut-validation-and-codec.md)）：

<!-- KB_LAB:lut_validate -->

---

## 5. TLA+ `lease_epoch` 租约围栏与僵尸 Worker 拦截

逐步回放 `JobQueueLease.tla` 验证的经典分布式故障：Worker A 遭遇长停顿、Worker B 以 `lease_epoch=2` 接管后，僵尸 Worker A 的延迟 ACK 如何被 `WHERE id=? AND lease_epoch=?` 精确拦截为 `409`（详见 [《KBoot via K》第 16 章](kboot-via-k/ch16-queues-zombie-fencing-worker-pools.md)）：

<!-- KB_LAB:tla_lease_fence -->

---

## 6. K 原生三阶段数学证明门禁（`k verify --solver builtin`）

在**合法契约**、**矛盾前提（`Vacuous`）**、**永真水契约（`Weak-Spec`）**与 **`i64` 溢出反例**四种案例之间切换，实时运行 K 编译器的零外部依赖三阶段 fail-closed 数学证明门禁（详见 [原生数学形式化验证 · 第 03 章](formal-verification/k-verify-gate-and-ci.md)）：

<!-- KB_LAB:k_verify_gate -->
