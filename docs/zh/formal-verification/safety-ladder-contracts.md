# 01 · 安全证明阶梯、函数契约与结构体不变量

K 语言将**零外部软件依赖的纯 K 数学形式化证明引擎**直接内置于 `k` 编译器中（默认 `--solver builtin`，亦支持可选 `--solver z3` 与 `--cross-check` 差分审计）。开发者无需安装 Z3、Coq、Lean 或任何第三方求解器，即可在编译期完成数组无越界、绝不中止、良基必终止、全输入域无整数溢出、结构体不变量与业务后置条件的数学证明。

```sh
k check app.k          # 类型检查 + BCE 越界消除 + checkfree/abortfree/total/nowrap + ensures 证明
k claims app.k --json  # 审计逐函数编译器静态安全声明与可达 FFI 假设清单
k verify app.k         # 零外部依赖三阶段自闭环数学形式化证明
```

---

## 1. 八级安全限定符与证明阶梯

K 将静态安全保证划分为逐级递进的契约体系。所有限定符既可标注在单个函数上，也可在模块文件顶部通过 `default ...;` 作为整文件默认契约强制生效：

| 层级 | 限定符 / 语法 | 编译器静态证明内容 | 无法证明时的编译行为 |
|---:|---|---|---|
| **L1** | `checkfree fn` / `default checkfree;` | 函数体（及可达调用）内**所有**数组、切片下标与子切片范围访问均严格合法，越界检查全部消除（BCE） | 残留哪怕 1 条运行时越界检查即拒绝编译 |
| **L2** | `abortfree fn` / `default abortfree;` | 蕴含 `checkfree`，并进一步证明绝不会触发 `abort()`、`exit()`、未证 `assert()`、空容器 `pop()`/`pop_n()`、受限容器 `push`/`append` 溢出、负数 `resize` 或未证整数除零/取模（含 `INT64_MIN / -1` 硬件陷阱） | 存在任意潜在运行时中止路径即拒绝编译 |
| **L3** | `total fn` / `default total;` | 蕴含 `abortfree`，并证明**良基必终止**（支持有限 `for`、单调 `while`、显式 `decreases`；拒绝 `loop {}`、`extern` 与未证递归）。`pure total fn` 允许后端生成 C `__attribute__((const/pure))` 级纯优化 | 存在潜在死循环、外调或未证递归即拒绝编译 |
| **L4** | `nowrap fn` / `default nowrap;` | 在满足 `requires` 的**全体合法输入域**上，函数内每条整数加减乘除与位移运算均不会发生机器整数溢出或补码回绕（由纯 K 内置证明器自动证明） | 存在任意整数溢出反例或无法证明即拒绝编译 |
| **L5** | `may_abort fn` | 在 `default abortfree;` / `default total;` 模块中的显式边界豁免声明；自动记入 `k claims` 并受 `--freeze` 防削弱锁追踪 | —（CI 中可审计并阻止未经审批的新增豁免） |
| **L6** | `requires` / `ensures` | 调用点静态校验前置条件 `requires`（已证则消除检查；`export fn` C ABI 入口强制保留运行时护栏），退出路径在全输入域上数学证明后置条件 `ensures` | `abortfree` 中未证 `requires` 或 `ensures` 证伪/未知即拒绝 |
| **L7** | `struct invariant` | 在字面量构造、`default(...)` 与受追踪字段修改（含可变引用 `w: Window&` 退出时）强制证明不变量；读取结构体参数时自动注入为前提条件 | 任意构造、默认值或写入可能破坏不变量即拒绝 |
| **L8** | `par for` + `requires distinct(a, b)` | 计数范围 + `abortfree` 循环体 + 禁止修改外层标量 + 单射仿射写下标 `a * i + c`（`a != 0`）+ 静态无别名切片；自动生成 OpenMP / Clang / GCC 并行与向量化指令 | 存在任意潜在跨迭代数据竞争或别名冲突即拒绝 |

> **关键边界（`S-004` 有符号除法陷阱）**：在 `abortfree` 与 `k verify` 中，仅证明 `b != 0` 并不足以保证有符号整数除法安全——在 x86-64/ARM64 上 `INT64_MIN / -1` 会触发除溢硬件陷阱或未定义行为。K 的证明器强制要求证明 `b > 0 || b <= -2 || (b < 0 && a >= 0)`。

---

## 2. 函数契约（`requires` / `ensures`）与 `nowrap fn` 无溢出证明

使用 `requires` 声明前置条件、`ensures` 声明带标签的后置条件（返回值统一绑定为 `result`），配合 `nowrap fn` 可在零外部求解器依赖下静态排除一切整数溢出：

```k
// 金融与额度计算：证明全输入域无 i64 溢出，且按基点折算后严格不超本金
nowrap fn calc_fee_cents(amount_cents: i64, bps: i64) -> i64
    requires valid_amount: 0 <= amount_cents && amount_cents <= 100000000000
    requires valid_bps: 0 <= bps && bps <= 10000
    ensures fee_bounded: 0 <= result && result <= amount_cents
{
    return (amount_cents * bps) / 10000;
}

nowrap fn sq_plus1(x: i64) -> i64
    requires bounded: -1000 <= x && x <= 1000
    ensures positive: result >= 1
{
    return x * x + 1;
}
```

### 编译期自动闭环与 C ABI 防线

- **无缝融入 `k check` / `k build` / `k run`**：对于线性越界分析（BCE）无法直接消解的非线性 `ensures`（如 `x * x + 1 >= 1`）与 `nowrap` 义务，编译器会自动无缝交由内置纯 K 证明器（`verify_native`）验证，失败即 fail-closed 阻断编译。
- **`export fn` C ABI 入口护栏**：即使 K 程序内部所有调用点都已静态满足 `requires`，导出的 `export fn` 仍会在 C ABI 入口保留运行时 `requires` 检查，防止外部 C/FFI 调用方绕过类型与契约前提传入非法参数。

---

## 3. `struct invariant`、可变引用与带负载 `enum`（ADT）

### 3.1 结构体不变量（`struct invariant`）

在结构体定义内直接声明 `invariant`，即可将业务不变式提升为编译期数学法则：

```k
struct Window {
    lo: i64 = 0,
    hi: i64 = 0,
    invariant ord: 0 <= lo && lo <= hi && hi <= 10000,
}

fn shift_window(w: Window, d: i64) -> Window
    requires 0 <= d && d <= 1000 && w.hi + d <= 10000
    ensures same_len: result.hi - result.lo == w.hi - w.lo
{
    // w 的入口前提已自动包含 0 <= w.lo <= w.hi <= 10000
    // 构造返回值时自动证明 0 <= w.lo + d <= w.hi + d <= 10000 且无溢出
    return Window { lo: w.lo + d, hi: w.hi + d };
}
```

不变量覆盖四条闭合路径（已堵死 `S-008` 字段修改后门）：
1. **字面量构造**：每次构造 `Window { ... }` 必须证明所有 `invariant` 成立。
2. **`default(T)` 默认值**：校验结构体默认值满足不变量。
3. **受追踪字段修改与 `TY_REF` 退出**：修改结构体字段或通过可变引用 `w: Window&` 退出函数时，必须重新证明不变量成立，且未受追踪的任意引用字段写入会被直接拒绝。
4. **参数读取自动假设**：接收 `w: Window` 或 `w: const Window&` 时，证明器自动将 `w` 的 `invariant` 注入已知前提。

### 3.2 可变引用参数（`T&`）、`old(x)` 与非别名门禁（`distinct`）

当函数通过可变引用参数修改调用方状态时，证明器严格区分**调用前态 `old(x)`** 与**退出后态 `x`**：

```k
fn credit_bounded(balance: i64&, delta: i64)
    requires 0 <= balance && balance <= 1000000
    requires 0 < delta && delta <= 100000
    ensures increased: balance == old(balance) + delta && balance > old(balance)
{
    balance += delta;
}
```

**可变参数别名门禁（`S-019`）**：若函数拥有多个可能指向同一内存的引用、切片或数组参数且至少一个会被修改（例如 `fn transfer(src: i64&, dst: i64&)`），证明器默认 **fail-closed 拒绝假设它们互不重叠**；开发者必须显式声明 `requires distinct(src, dst)`，且所有调用点都会被 BCE 与 `k verify` 严格检查是否真的互不别名（包括穿透结构体字段如 `p.hi` 与 `p` 的子别名检测）。

### 3.3 代数数据类型（`enum` ADT）与路径敏感 `match`

支持无负载枚举与带标量负载的变体（`Opt.Some { val: x }`），在函数体、`requires` 和 `ensures` 中逐路径验证 `match` 及其负载绑定：

```k
enum ConnState { Idle, Open, Closed }

fn conn_step(s: ConnState, close: bool) -> ConnState
    ensures not_idle: result != ConnState.Idle
{
    return match s {
        Idle => if close { ConnState.Closed } else { ConnState.Open },
        Open => if close { ConnState.Closed } else { ConnState.Open },
        Closed => ConnState.Closed,
    };
}
```

---

## 4. `k check --bce-lines` 与 `k claims` 逐行审计

在引入复杂后置条件前，可先利用编译器内置审计命令精确查看每一行代码保留了哪些运行时边界检查、以及函数依赖了哪些 FFI 假设：

```sh
# 逐行输出每条数组/切片访问是否已消除边界检查
k check --bce-lines app.k

# 导出全程序静态安全声明（checkfree / abortfree / total / nowrap / may_abort / FFI）
k claims app.k --json

# 严格门禁：若可达调用图中出现任何未声明的 extern FFI，直接返回退出码 1
k claims app.k --json --fail-on-assumed-ffi
```

下一步阅读：[02 · 循环归纳、良基递归与 V14–V24 高级证明能力](loops-recursion-and-advanced.md)。
