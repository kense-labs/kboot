# 02 · 循环归纳、良基递归与 V14–V24 高级证明能力

除函数级前置/后置条件外，K 的内置纯 K 证明器原生支持**霍尔循环归纳、零可信基 Houdini 综合、良基直接/互递归强归纳、双变量嵌套量词、零依赖有界浮点实数求解、可空引用流敏感空安全、多返回值与无竞态 `par for` 并行证明**。

---

## 1. 循环霍尔逻辑（`invariant`、`decreases`、早退）与零开销 `ghost`

`k verify` 对 `while` / `for` 循环生成严格独立的五项霍尔逻辑验证条件（VC），任意一项失败均 fail-closed 报错：

1. **初始基例（Base Case）**：进入循环前 `invariant` 必须成立；
2. **归纳保持（Preservation）**：假设迭代前 `invariant && cond` 成立，执行一轮循环体后 `invariant` 仍成立；
3. **良基终止（Termination）**：进入循环时 `decreases >= 0`，且每轮迭代后 `0 <= decreases' < decreases`；
4. **循环体安全与早退（Body Safety & Early Exit）**：循环体内所有下标、除法、溢出与 `assert` 均安全；遇到 `return` 须证明函数 `ensures`，遇到 `break` / `continue` 须满足对应退出/下轮不变量；
5. **正常退出（Normal Exit）**：仅依据 `invariant && !cond`（不泄漏循环体内局部假设）推导后续语句与函数 `ensures`。

使用 `ghost let`、`ghost var` 与 `ghost { ... }` 编写的证明辅助变量仅参与编译期类型检查与数学证明，**严禁流向或修改任何运行时状态，编译后生成 0 字节机器指令**：

```k
fn binary_search(xs: const i64[:], key: i64) -> i64
    requires xs.len <= 1000
    ensures found_ok: result < 0 || (0 <= result && result < xs.len && xs[result] == key)
{
    var lo: i64 = 0;
    var hi: i64 = xs.len;
    ghost var steps: i64 = 0;
    while lo < hi
        invariant 0 <= lo && lo <= hi && hi <= xs.len && steps >= 0
        decreases hi - lo
    {
        ghost { steps += 1; }
        let mid = lo + (hi - lo) / 2;
        if xs[mid] == key { return mid; }
        if xs[mid] < key { lo = mid + 1; } else { hi = mid; }
    }
    return -1;
}
```

### 零可信基 Template Houdini（无手工 `invariant` 自动综合）

对未手写（或仅部分手写）`invariant` 的 `for` 与 `while` 循环（`S-024` / `S-028`），内置证明器会自动运行 **Zero-TCB Template Houdini**（含 `while` 自动良基终止性度量综合）：
- 候选不变量集合经迭代消去收敛后，**每一条综合出的不变量都必须重新通过完整的霍尔基例 + 保持性 + 终止性证明**；
- 绝不信任启发式综合器本身，**零可信计算基（TCB）膨胀**；若候选不足以证通，则严格 fail-closed 返回 `Unknown`。

---

## 2. 良基直接递归与互递归强归纳（`recursive fn` + `decreases`）

直接递归与互递归（`f <-> g`）通过调用图可达性检测（`S-015` / `S-016`）强制遵循**良基强归纳法**：

1. 任何处于递归或互递归环路中的函数**必须**显式声明 `decreases` 度量，否则 fail-closed 报错——彻底杜绝非终止函数 `f(x) = g(x) = f(x)` 循环自证任意 `ensures`。
2. 函数入口必须证明 `decreases(params) >= 0`。
3. 在每个递归或互递归调用点，证明器**先**验证 `requires(args)` 与严格递减 `0 <= callee.decreases(args) < caller.decreases(params)`，**之后**才允许假设被调函数的归纳假设 `ensures(args, call_result)`。

```k
recursive fn tri_sum(n: i64) -> i64
    requires 0 <= n && n <= 1000
    ensures closed: 2 * result == n * (n + 1)
    decreases n
{
    if n == 0 { return 0; }
    return n + tri_sum(n - 1);
}
```

---

## 3. `spec fn`、双变量嵌套量词、`swap` 帧与无竞态 `par for`

- **`spec fn`**：纯数学规约预言机，编译期彻底擦除（0 运行时成本），支持标量、子切片与标量结构体参数。
- **单变量与双变量嵌套量词（`S-032`）**：基于 McCarthy `select`/`store` 数组理论、分段边界劈分与 Omega-Test 最小填充 Fourier-Motzkin 消元，零依赖内置证明器原生支持：
  - 切片单调有序性：`forall(i in 0..xs.len) forall(j in i+1..xs.len) xs[i] <= xs[j]`
  - 二分查找精确不存在后置条件：`result == -1 && forall(k in 0..xs.len) xs[k] != key`
  - `swap(xs, i, j)` 数组帧不变性（除 `i`/`j` 外所有下标值与 `old(xs[k])` 严格相等）
- **`prove(cond)`**：由 BCE 直接消解的零运行时开销编译期断言。
- **静态无数据竞争并行循环 `par for`**：校验计数范围 + `abortfree` 循环体 + 无外层标量修改 + 单射仿射写下标 `a * i + c`（`a != 0`）+ `requires distinct(dst, src)`，通过后自动在生成的 C 代码中注入 `#pragma omp parallel for`、`#pragma clang loop vectorize(enable)` 与 `#pragma GCC ivdep`：

```k
fn par_add1(dst: i64[:], src: const i64[:])
    requires dst.len == src.len
    requires distinct(dst, src)
{
    par for i in 0..dst.len {
        dst[i] = src[i] + 1;
    }
}
```

---

## 4. V14–V24 高级数学验证能力全景

K 的内置证明器（`--solver builtin`）已演进至 **64 符号变量 `I128` 精确多项式 + 缩放实数 LRA/FM + SOS/McCormick 引擎**，与外部 Z3 保持双后端语义一致：

| 里程碑 | 能力域 | 精确证明机制与声音性保障 |
|---|---|---|
| **S-017 / S-018** | 可变调用 Havoc 与泛型全特化 | 跨函数调用含 `T&` / 可变切片参数时，先证被调 `requires`、再 Havoc 实参并用 `old(...)` 绑定被调 `ensures`；泛型函数强制验证**全部活跃特化实例**（防止 `i64` 过而 `u8` 溢出漏网） |
| **S-020** | 无契约 `pure fn` 安全伴随谓词 | 为辅助 `pure fn` 生成 `spec_ok` 安全谓词，拦截运行时调用潜在除零或溢出 |
| **S-022** | 流敏感可空引用 `T&?` / `Struct&?` | 编码为 `(is_some: Bool, val: T)`，沿 `if p`、`p ?? fallback`、`!= null` 精确收窄；未判空解引用立即报反例 |
| **S-023** | 多返回值契约与 `as!` 精确回绕 | 多返回值函数（`-> i64, bool`）按 `result_0..result_7` 绑定并跨调用传播；`x as! T` 按精确二进制补码/取模建模，`x as T` 强制校验范围不越界 |
| **S-024** | 嵌套标量结构体与子切片 `xs[lo..hi]` | 联合验证内/外层 `struct invariant` 与链式修改（`r.origin.x += dx`）；子切片证明 `0 <= lo <= hi <= xs.len`、`sub[k] == xs[lo + k]` 及分区不相交 `distinct(xs[0..mid], xs[mid..xs.len])` |
| **S-025 / S-026** | **零依赖内置有界浮点 `Real` 契约** | 默认 `--solver builtin` 无需 Z3：精确缩放实数 Fourier-Motzkin + FM 行紧化 McCormick 双线性包络 + 凸组合包络 + 传递式浮点 `struct invariant`（如 `AABB2`、`lerp_f64`）。未声明有限上下界的浮点参数 fail-closed 返回 `Unknown`，浮点除零直接捕获 `Counterexample` |
| **S-027** | 可增长/有界容器与 SoA 结构体切片 | 支持 `T[>..]` / `T[..N]`（`push`/`pop`/`pop_n`/`clear`/`len`/`cap`/`old(buf.len)` 容量与下溢 VC）、结构体定长数组字段（`Ring8 { data: i64[8] }`）以及标量结构体切片 SoA 建模（读写自动重验证 `struct invariant`） |
| **S-028** | 64 变量求解器、变量移位与位运算 | 符号变量上限扩至 64；`x << k`/`x >> k` 强制 `0 <= k < 64` 移位 VC；非负位运算区间公理（`x & y`、`x \| y`、`x ^ x == 0`）与复合结构体/枚举 `==`/`!=` |
| **S-031** | 控制流完备性（`defer` / CPS / `guard`） | `defer` LIFO 展开覆盖正常退出、早退 `return`、`break`/`continue`；续延栈 CPS 建模任意嵌套 void/值早退（直接解锁熔断器状态机等复杂控制流证明）；全左值复合赋值与 `++`/`--` |
| **S-033** | 比例缩放除法、原生 `min/max/abs/clamp`、浮点 SOS / 卡尔曼与精确 `~x` | 证明整数比例缩放 `0 <= (part * 10000) / total <= 10000`、原生 `std::min`/`max`/`abs`/`clamp`（含 `abs(INT64_MIN)` 守卫）、三次 Hermite `smoothstep` SOS（`0 <= t^2*(3-2*t) <= 1`）、卡尔曼增益与后验方差收缩（`0 <= P/(P+R) <= 1`、`0 <= (1-K)*P <= P`）以及精确按位取反 `~x` |

### 综合示例：嵌套结构体 + 多返回值 + 流敏感可空引用

```k
struct Point {
    x: i64 = 0,
    y: i64 = 0,
    invariant nn: x >= 0 && y >= 0,
}

struct Rect {
    origin: Point = Point {},
    w: i64 = 1,
    invariant pos: w > 0,
}

fn checked_div(a: i64, b: i64) -> i64, bool
    requires 0 <= a && a <= 1000 && 0 <= b && b <= 1000
    ensures ok_div: (!result_1 && b == 0 && result_0 == 0)
        || (result_1 && b > 0 && result_0 == a / b && result_0 >= 0)
{
    if b == 0 { return 0, false; }
    return a / b, true;
}

fn read_opt(p: const i64&?, fallback: i64) -> i64
    requires fallback >= 0 && (p == null || (p >= 0 && p <= 1000))
    ensures exact: (p != null && result == p) || (p == null && result == fallback)
{
    return p ?? fallback;
}
```

下一步阅读：[03 · 三阶段自闭环证明门禁、密码学证书与 CI 审计](k-verify-gate-and-ci.md)。
