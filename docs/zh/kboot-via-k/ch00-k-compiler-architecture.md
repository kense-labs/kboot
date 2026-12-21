# 第 0 章 · K 编译器架构设计与编译流水线全解

要彻底理解为什么 KBoot 能在**零 C/C++ 胶水、零运行时反射、零 GC**的前提下把完整全栈框架压进 **237 KB** 并跑出 **1.007M rps**，必须先打开 **K 编译器（`klang`）** 的引擎盖。K 是一门 **100% 纯 K 自举**的系统编程语言（编译器主体位于 `klang/src/k/compiler/`，全仓零 C++，由 `bootstrap/k_selfhost.{c,h}` 引导），通过单一受检 AST 驱动原生 C11 AOT、实验性 Apple Silicon AArch64 Mach-O、WASI Preview 1 WebAssembly 与进程内 TinyCC JIT 四条执行路径。本章自前端至代码生成与运行时，逐遍解剖 K 编译器的核心数据结构、算法选择与硬件优化设计。

---

## 0.1 编译器整体架构与六大限界上下文

K 编译器按 DDD 限界上下文严格切分职责，CLI 与语言服务器（`k lsp`）共享同一套前端与离线解析器：

| 限界上下文 | 纯 K 核心模块 | 核心职责与设计边界 |
|---|---|---|
| **程序加载（Program loading）** | `lexer.k`、`parser.k`、`program.k` | 源码读取（剥离 UTF-8 BOM）、离线/缓存导入图后序遍历、全局初始化定序、错误恢复 |
| **名称消解（Name resolution）** | `resolve.k` | 结构体/枚举/泛型/别名消解，将未限定引用锚定至词法命名空间 `ns` |
| **语言语义与全程序特化** | `tc_*.k`（`TypeCheck`） | 按调用图顺序检查并按需克隆特化体（`FnSpec`）、静态引用根与来源（provenance）分析、生命周期与可写性证明 |
| **优化器（Optimizer）** | `opt.k` | 常量传播/折叠、冷热感知内联、基线情况内联、累加器尾递归消除、`min`/`max` 重组与循环形态塑造 |
| **越界消除与内置定理证明器** | `bce.k`、`verify_native.k`、`verify_smt.k` | 差分约束图 Bellman-Ford 越界消除（`checkfree`/`abortfree`）+ 64 变量 `I128` 零依赖数学证明引擎（`nowrap`/`k verify`） |
| **代码生成与运行时（Codegen）** | `cg_*.k`、`jit.k`、`src/runtime/` | 紧凑字节布局、按成员拆包调用约定、编译期有界虚拟数据栈、原地构造、`libdivide`、多版本 `simd fn`、自动机最小化 `MergeSpecs` |

### 纯追加 `Ast` 竞技场与 64 MB 编译线程栈

- **零析构 Append-Only `Ast`**：所有语法节点、类型表达式、符号、`VarDef`、结构体/枚举实例与 `FnSpec` 均存放在纯追加表中，树间仅用索引/指针互指，无任何节点析构开销。类型表达式作为共享模板存在；函数体在每次特化时被克隆（`Node::Clone`），并保留指向源码原始节点的 `Node::origin` 用于精确诊断与 `k lsp`。
- **64 MB 独立编译栈（`RunOnCompilerStack`）**：因为类型检查器按调用图深度递归特化，而 OS 主线程默认栈仅 1–8 MB，驱动层在保留 64 MB 虚拟地址空间的独立线程上运行直至 C 代码生成（以及 TinyCC 解析），仅对实际触达的页提交物理内存；macOS 窗口创建或 JIT 执行再切回主线程。
- **可选微内核解耦**：`Cordis` 组件微内核（`extensions/cordis/`）默认 `K_ENABLE_CORDIS=OFF` 与核心编译器完全解耦，保持核心编译管线轻量纯粹。

---

## 0.2 七阶段编译流水线总览

```mermaid
flowchart LR
    S1["1. Parse<br/>lexer.k / parser.k<br/>Append-only Ast"] --> S2["2. Resolve<br/>resolve.k<br/>别名与命名空间消解"]
    S2 --> S3["3. Typecheck<br/>tc_*.k<br/>调用图特化 FnSpec<br/>引用根 & 生命周期"]
    S3 --> S4["4. Optimize<br/>opt.k<br/>热/冷内联 · TRE<br/>循环形态塑造"]
    S4 --> S5["5. BCE + Prover<br/>bce.k / verify_native.k<br/>差分约束 · 64变量证明"]
    S5 --> S6["6. Codegen<br/>cg_*.k<br/>数据栈 · 原地构造<br/>MergeSpecs 去重"]
    S6 --> S7["7. Backend<br/>C11 AOT (-O3 --lto)<br/>ARM64 / WASI / TCC JIT"]
```

前端解析阶段的两个关键工程设计：
1. **语法降糖前置**：`guard cond else { ... }` 在解析阶段直接降级为扁平 `if`（将块剩余语句放入无花括号的 `then` 续延，彻底避免长串 `guard` 触发 MSVC 128 层 / Clang 256 层代码块嵌套上限）；`defer` 注册于所属 `CScope` 并沿正常退出、`return`、`break`、`continue` 逆序展开。
2. **IDE 级无损错误恢复**：语句出错时 `Resync` 依据词法未闭合花括号深度 `DepthBefore` 精准跳至语句边界，保留已解析成员与残缺 `Dot::incomplete` 节点供 `k lsp` 类型推导与自动补全，同时标记损坏函数为 `broken` 以避免级联误报。

---

## 0.3 调用图全程序特化（`FnSpec`）与引用根（Reference Root）系统

传统语言靠运行时虚表、堆闭包与垃圾回收换取泛型和内存安全；K 编译器选择在类型检查阶段**按调用图顺序进行全程序特化**——从全局变量、`main`、`thread_fn` 及导出函数出发，为每个具体调用上下文生成专属 `FnSpec`：

| `FnSpec` 特化键组成 | 决定内容 | 硬件与架构收益 |
|---|---|---|
| `argtypes` / `bindings` | 具体实参类型与显式/推导类型变量 | 彻底单态化，零装箱、零接口虚表 |
| `roots`（每参一个 `RootArg`） | 引用/切片的**根类（root class）**、作用域深度 `depthkey`、可写性、`reusable` 池来源 | 静态证明生命周期与别名边界，无需借用检查器生命周期标注地狱，也无需 GC |
| `fnvals` / `lexparent` | 绑定的函数值身份（块节点或命名函数）及词法环境 | 闭包/高阶函数在调用点直接内联拼接（`EmitFvCall`），零堆分配闭包对象 |
| `litparams` / `narrowedenv` | 编译期字面量参数与已收窄的可选引用 `T&?` | `const for` 与空安全收窄直接跨调用传播 |
| `envreads` / `needs` | 自由变量读取前态与外层 `return ... from` 目标特化 | 支持无异常表开销的零成本非局部返回 |

### 精确根（`RGF_EXACT` + `RGF_CONCRETE`）与 C `__restrict`

- **精确根（Exact Root）** 是对底层存储同一性的断言，而**非精确根**仅提供存活期上界（outlives bound）。
- `RootArg::exact` 与 `RootArg::concrete` 在到达同一 `FnSpec` 的所有调用点上取逻辑与（AND）。当两个不同正根类的参数均满足 `RGF_EXACT && RGF_CONCRETE` 且无全局/捕获别名时（已通过 `S-001` Z3 声音性定理与变异体证明），代码生成直接发射 C **`__restrict`** 指针修饰，解锁 Clang/LLVM 激进的寄存器缓存与自动向量化。

---

## 0.4 优化器（`opt.k`）：保护热路径 iCache 与重塑循环

`Optimizer` 在 BCE 与代码生成之前原地改写活跃特化体，遵守铁律：**绝不改变发布语义，也绝不把除零、失败 `as` 或越界索引折叠消除**。

1. **冷分支隔离（`K_NOINLINE`）**：将 `guard` 的 `else` 分支或以 `return`/`break`/`abort`/`exit` 结尾的错误路径识别为冷分支（`colddepth`）。冷分支中的大函数不仅拒绝单次使用内联，还显式标记 `K_NOINLINE`——防止 C 编译器把只调用一次的错误处理静态函数内联进热路径污染 L1i 缓存。
2. **嵌套深度与表达式溢出保护**：内联器强制限制 C 代码块嵌套 `MAXNEST = 64`，并在表达式嵌套达到 `SPILLDEPTH = 32` 时自动拆出临时变量，既防止深链内联平方级内存膨胀，又规避 Clang `-fbracket-depth=256` 与 MSVC C1061 崩溃。
3. **基线情况内联（`BaseCaseInliner`）**：对以 `if c { return e; }` 开头的 `recursive fn`，在自调用点直接展开基线判断，消除完整树遍历中 **50%** 的函数调用。
4. **累加器尾递归消除（`TailRecursion`）**：在 `-O1` 及以上，将返回单机器整数且尾部为 `E op self(args)`（满足结合律 `+ * & | ^`）的自递归直接改写为 `var acc = identity; loop { ... }`。
5. **`min`/`max` 依赖链重组（`Reassociator`）**：将携带跨迭代循环依赖的操作数移至归约链最末，缩短编辑距离/DP 循环的关键延迟路径。
6. **循环形态塑造（`LoopShaper` → `GenBlocked`）**：
   - **`stripk`（条带开采，`K ∈ 2..16`）**：检测到循环体计算 `i % K` 时自动分块展开并将 `i % K` 替换为编译期常量 `l`，使 `T[K]` 彻底驻留寄存器（例如 SHA-256 消息调度的 8 个 `u32` 通道直接变成 2 个 SSE/NEON 向量）；
   - **`sumred`（按序求和，`K = 8`）**：因浮点加法不满足结合律，先向量化计算 8 项存入局部数组，再严格按原顺序逐个累加——**比特级精确且充分向量化**；
   - **`lenbound <= 8` 展开与 `While::countdown` 递增化**：把短邻接表循环展开为直线代码，将 `while (v > 0) { v--; }` 重写为递增 `for`，命中 Clang 最佳归纳变量识别模板。

---

## 0.5 差分约束越界消除（`bce.k`）与零依赖数学证明器（`verify_native.k`）

K 的 `checkfree fn` 与原生数学形式化验证直接植根于编译器的第五阶段：

### 1. 流敏感差分约束域（`bce.k`）
- **约束图与最短路**：维护形如 `l <= r + c` 的差分约束事实（单状态上限 `MAXFACTS = 200`），通过带饱和权重的 **Bellman-Ford 最短路径（`Dist`）** 回答任意上下界查询。内建公理 `0 <= len <= 2^48` 保证 `len - 1`、`i + 1`、`len + len` 永不溢出。
- **代次基（Generation-Tagged Bases）**：每个变量或长度基携带代次 `(v, g)`。写入或修改推进代次而非抹除历史事实；`push` 自动桥接 `old <= new`（`ExactLenStep`: `new == old + k`），`pop` 推进失效，因此 `push` 前建立的上界在 `push` 后依然成立，而 `pop` 后自动失效。
- **线性缩放基（`Lin`）与反向推导（`QuotBack`）**：追踪 `x * m`、`x << k`、`x >> k`、`x / m` 的保序关系（证明 `r.len == 2 * n` 下 `r[2*i+1]` 与 `flags[j >> 5]` 越界消除），并能从 `resize((n + 31) >> 5)` 反向推出 `n < 2^53`。
- **三遍循环分析与 `Phi` 交汇**：每个循环按 `kills`（提取修改摘要）→ `recording`（捕获单调 `v >= 0` / `v <= len` 不变量）→ 正式遍历三步运行；分支汇合点对重绑定变量计算双向最短路交汇（`Meet` / `Phi`）。

### 2. 无缝衔接内置纯 K 数学证明器（`verify_native.k`）
- 对于超出线性差分域的 `nowrap fn`、非线性 `ensures`、`struct invariant`、双变量量词与有界浮点契约，编译器直接交由内置 **64 变量 `I128` 精确多项式 + 缩放实数 Fourier-Motzkin + McCormick 双线性包络**引擎执行三阶段 fail-closed 证明（`K_WITNESS` → `K_MUTANT` → `K_PROOF`）。完整语法与 CI 工具链详见 [原生数学形式化验证](../formal-verification/safety-ladder-contracts.md)。

---

## 0.6 硬件感知代码生成与运行时（`cg_*.k` & `src/runtime/`）

KBoot 在 31 项基准测试中全面击败 Rust `axum + tokio + ring`，背后离不开 K 编译器代码生成层的七项底层硬件设计：

### 1. `#pragma pack(1)` 精确字节布局与内联短拷贝/短比较
- 定长类型紧凑打包无隐式尾部填充；`k_memeq` 与 `k_memcpy` 对 **`<= 16 B`** 使用两次重叠字加载，对 **`<= 256 B`** 按 16 B 步进展开（大于 256 B 才调 `memcmp`/`memcpy`），避开标准库函数调用与长度分发开销——在 ~60 字节键查找与字符串拼接中实测提速 **20%**。

### 2. 按成员拆包调用约定（`ParamFields`）
- 切片 `{data, len}`、胖引用 `k_rref {hdr, stk}`、池 `k_pref {hdr, stk, fl, flstk}` **绝不作为整块结构体传参**，而是拆包为独立 C 标量形参放进 CPU 寄存器。
- **为什么极度关键？** 在 Windows x64（超过 8 B）与 AArch64（超过 16 B）ABI 中，整值结构体传参会退化为“调用者栈拷贝 + 隐藏指针”，导致 Clang 在循环每次写入字节后因潜在指针别名被迫反复从内存重载切片，甚至触发 Store-Forwarding 停顿（曾让递归下降解析器耗掉一半时间在入口拷贝参数）。按成员拆包后，切片元数据永不落入函数体可达内存。

### 3. 编译期有界虚拟数据栈（`K_STACK_RESERVE` + `K_STACK_GAP`）
- 所有动态/可扩容局部变量（如 `u8[>..]`）不走 `malloc`/`free`，而是分配在每线程的**虚拟内存数据栈块**上：每条栈默认保留 **`2 GB`** 虚拟地址空间（`K_STACK_RESERVE`，仅按需提交物理页）并紧跟一块未映射保护页（`K_STACK_GAP`）。
- 编译器通过隐藏整数参数 `k_sp` 以静态偏移 `K_STACK(k_sp + k)` 寻址各函数的数据栈，并在编译期沿调用图计算全程序同时活跃的**最大栈数量 `BoundStacks`**（默认上限 `K_MAX_STACKS = 1024`，超限直接编译报错；运行时零检查），再用 `K_STACK_BUDGET`（默认 `32 TB`）自动规划 `hardware_threads()` 上限。
- 作用域退出（及 `defer`）仅需一条指令把栈顶水位线指针回拨，归还物理页则通过 `os.trim_memory`（Linux `MADV_DONTNEED`、macOS 原子 `MAP_FIXED`、Windows `decommit`）。

### 4. 原地构造（`Dst`）、具名返回值（NRVO）与 `_er` 元素序列孪生函数
- 每个表达式面向目标目的地 `Dst`（C 左值或目标数据栈顶）直接构造，控制流各分支透传同一 `Dst`。
- 对变长数组返回值，编译器自动生成第二个 **`_er`（element-run）孪生函数**直接输出裸元素序列加计数，使 `v.append(f())` 直接把 `f()` 的结果写到 `v` 顶部，**彻底消除中间缓冲区分配与拷贝**。

### 5. 循环不变除数魔数（`libdivide`）、可推测直线 `&&`/`||` 与多版本 `simd fn`
- **循环除数魔数（`k_divu_gen` / `k_divu32_gen`）**：将循环内不变的无符号/非负除法与取模在循环前一次性算成乘移魔数，32 位除法可向量化（实测提速 **4.3x–7x**）。
- **分支链 vs 可推测直线 `&&`/`||`**：普通分支保留零冗余跳转链；在无副作用且边界已由 BCE 证明的直线内层循环中，自动转为 `&`/`|` 合并（解锁 Clang if-conversion 与 SIMD，实测提速 **5.4x**），而在早退循环（如 JSON 跳空白、A* 堆下滤）中严格保持短路避免退化。
- **显式多版本 `simd fn` 与 `K_VEC`**：通过内联汇编 `cpuid` + `xgetbv`（检查 OS 的 YMM/ZMM 寄存器保存状态）在首次调用时以 relaxed 原子缓存分发基准 / AVX2 / AVX-512；全单元开启 `#pragma clang fp contract(off)` 保证跨平台比特级一致，仅在显式 `math::mul_add` 处启用 FMA；对 2/4/8/16 通道纯浮点聚合体自动发射 GCC 向量指令（`k_vf64_4`）。

### 6. 自动机最小化 `MergeSpecs`（`237 KB` 二进制的关键幕后功臣）
- 虽然全程序特化会因引用根不同产生多份 `FnSpec`，但在所有 C 代码生成完成后，`MergeSpecs`（`codegen_merge.h`）会将每份特化体抹去自身引用与远距返回编号后按**确定性有限自动机最小化算法**不断细分等价类，每组仅保留一份函数体并统一重写调用点。
- 例如在递归下降 JSON 解析器中，`MergeSpecs` 直接砍掉 **23%** 的生成 C 代码；在 KBoot 中，它将跨路由、跨仓储、跨控制器的同构特化体高度折叠，最终把整套全栈框架压进 **237 KB**（完整驻留单核 L2 缓存）。

### 7. 零头文件动态库绑定表（`extern "lib"`）
- 对于 `extern "sqlite3" { ... }` 声明，编译器不依赖任何 C 头文件或链接器 `-lsqlite3`：它生成静态函数指针 `k_dl<N>_<symbol>` 以及 `k_dllibs[]`、`k_dlbinds[]` 两张只读表，由 `k_program_init` 启动时调用 `k_dl_bind` 按平台名自动绑定。这正是 KBoot 能在 macOS、Linux、Windows 上实现 **0 C/C++ 文件、无需 C 头文件 SDK** 跨平台直连 SQLite3 的底层机制。

---

下一章：**[第 1 章 · AOT 原生代码生成、237 KB L2 驻留与 iCache 物理 →](ch01-aot-binary-icache-execution.md)**
