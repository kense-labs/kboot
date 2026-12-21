# 03 · 三阶段自闭环证明门禁、密码学证书与 CI 审计

形式化验证最容易踩的两个陷阱是**空洞前提（`false ==> anything`）**和**永真水契约（`result == result`）**。`k verify` 通过强制 fail-closed 的三阶段门禁、密码学防篡改证明证书、防削弱哈希锁与双求解器差分审计，把证明闭环直接接入生产 CI/CD。

---

## 1. 三阶段自闭环证明门禁

`k verify` 对每一条 `ensures` 契约依次执行三个不可跳过的 fail-closed 阶段：

| 阶段 | 内部查询 | 校验问题 | 拦截的伪证明 | 定级输出 |
|---|---|---|---|---|
| **阶段 1 — 见证检测** | `K_WITNESS` | `requires` 前置条件本身是否存在至少一组可满足的合法输入？ | 阻断矛盾前提（例如 `x > 10 && x < 5`）空洞推出任意结论 | `Vacuous`（直接失败） |
| **阶段 2 — 植入变异体** | `K_MUTANT` | 扰动函数返回值或可变输出后，是否能使 `ensures` 失败？ | 阻断永真水契约（例如 `result >= result` 或永远为真的分支），确保契约真正具备检出 Bug 的杀伤力 | `Weak-Spec`（直接失败） |
| **阶段 3 — 全域数学证明** | `K_PROOF` | 在满足 `requires` 的全体合法输入域上，所有溢出、越界、除零、循环/递归 VC 与 `ensures` 是否恒成立？ | 数学证通全部输入，或在失败时给出具体可复现反例 | `SMT-Verified` / `Counterexample` / fail-closed `Unknown` |

> **严格 Fail-Closed 原则**：只要出现任意一条 `Vacuous`、`Weak-Spec`、`Counterexample`、`Unknown` 或 `Timeout`，`k verify` 一律返回非零退出码，**绝不**静默放行或签发 `--proof-cert` 证明证书。

<!-- KB_LAB:k_verify_gate -->

---

## 2. `k verify` 与 `k claims` 完整命令行参考

| 选项 | 适用子命令 | 功能说明 |
|---|---|---|
| `--solver builtin\|z3` | `verify` | 选择零外部依赖内置纯 K 证明器（默认 `builtin`）或外部 Z3 求解器 |
| `--cross-check` | `verify` | 对每条验证义务**同时运行 `builtin` 与 `z3`** 进行差分审计；出现任意分歧（如一方 `SMT-Verified` 而另一方 `Counterexample`）立即标记 `CROSS-CHECK SOUNDNESS DISAGREEMENT` 并 fail-closed 退出 |
| `--only <prefix>` | `claims`、`verify` | 仅审计或验证限定名以 `<prefix>` 开头的函数 |
| `--dir <dir>` | `verify` | 递归扫描并批量验证 `<dir>` 下全部 `.k` 源文件（任意文件失败或目录为空均返回非零） |
| `--json` | `claims`、`verify` | 输出机器可读的结构化 JSON 证明报告、逐条义务定级与反例模型 |
| `--stats` | `verify` | 输出本次验证的函数数、义务总数与耗时统计摘要（`--json` 下写入 `summary.stats`） |
| `--timeout <ms>` | `verify` | 单条验证义务的求解超时上限（毫秒，默认 `5000`） |
| `--no-cache` | `verify` | 跳过 `K_HOME/verify-cache` 中的 SHA-256 证明缓存重新求解 |
| `--freeze <lock>` / `--check-freeze <lock>` | `verify` | 生成或校验所有函数限定符（`checkfree`、`abortfree`、`total`、`nowrap`、`may_abort`）、契约内容与可达 FFI 清单的 SHA-256 锁；任何删弱契约或偷加豁免均触发 `ESCAPE_HATCH` 失败 |
| `--proof-cert <path>` | `verify` | 仅当 `final_ok == true`（全部义务通过）时签发防篡改 SHA-256 证明证书至 `<path>`（受 TLA+ `CertBindsAllSpecs` 保护） |
| `--verify-cert <path>` | `verify` | **离线密码学验签** `--proof-cert` 证书与当前源码/契约（零求解器调用；校验 `certificate_sha256`、`source_sha256` 与 `contracts_sha256`，任何篡改或源码漂移立即拒收） |
| `--emit-smt2 <dir>` | `verify` | 即使在零依赖 `--solver builtin` 模式下，也可导出逐条 `K_WITNESS` / `K_MUTANT` / `K_PROOF` 的标准 SMT-LIB2 脚本供独立第三方外部审计 |
| `--sarif <path>` | `verify` | 导出富 SARIF 2.1.0 静态分析报告（含 5 条规则元数据、`clauseExpr`/`witness` 属性与 `codeFlows` 反例追踪路径），可直接对接 GitHub Code Scanning |
| `--emit-repro <dir>` / `--replay` | `verify` | 将反例自动生成为可独立编译运行的 `.k` 复现文件，并可配合 `--replay` 自动执行 `k run --no-bce` 实跑确认违约 |
| `--bmc` / `--unwind <N>` | `verify` | **零外部依赖内置纯 K 有界模型检测**：对未写手工 `invariant` 的循环自动展开至深度 `<N>`（默认 `16`）；结果严格定级为 `Bounded-Checked`，绝不与无界 `SMT-Verified` 混淆 |
| `--emit-bmc <file.c>` | `verify` | 导出完整自包含 C11 CBMC / ESBMC 校验桩（支持标量、结构体与不变量、切片 `K_BMC_UNWIND` 与枚举，通过 `clang -std=c11 -Wall -Wextra -Werror`） |
| `--fail-on-assumed-ffi` | `claims` | 可达调用图中若包含任意 `extern` FFI 声明，直接返回退出码 1 |
| `--no-mutant-check` | `verify` | 跳过阶段 2 的 `Weak-Spec` 变异体检测（仅调试用，生产 CI 严禁开启） |

---

## 3. 生产级 CI/CD 审计流水线模板

```sh
# 1. 零外部依赖全目录批量证明 + 统计 + 签发证书 + SARIF 2.1.0 + 独立 SMT-LIB2 审计脚本
k verify --dir src/ \
  --stats \
  --sarif build/verify.sarif.json \
  --proof-cert build/verify.cert.json \
  --emit-smt2 build/audit_smt2/

# 2. 发布前离线密码学验签（零求解器耗时，拦截构建物与源码漂移）
k verify --verify-cert build/verify.cert.json src/billing.k

# 3. 契约防削弱锁（PR 审查门禁：禁止删弱 ensures、移除 nowrap/abortfree 或偷加 may_abort/FFI）
k verify --freeze verify.lock src/billing.k
k verify --check-freeze verify.lock src/billing.k

# 4. 关键金融/安全模块启用双求解器差分交叉审计（builtin vs Z3）
k verify --cross-check --stats src/billing.k

# 5. 失败时自动生成具体反例并编译实跑回放
k verify --emit-repro build/repro --replay src/billing.k

# 6. 纯 K 模块零 FFI 逃逸审计
k claims --json --fail-on-assumed-ffi src/billing.k

# 7. 无手工 invariant 循环的内置有界模型检测（定级为 Bounded-Checked）
k verify --bmc --unwind 16 --json src/parser.k
```

---

## 4. 编译器自身元验证与可信计算基（TCB）透明化

K 编译器不仅验证用户代码，还对**自身的证明引擎、BCE 域、`restrict`/`par for` 规则、缓存协议与证书验签**执行持续的形式化元验证（`klang/verification/verify_all.py`）：

- **44 条 Z3 SMT2 声音性定理 + 35 个植入变异体**（`verification/bce_and_restrict.smt2`）：逐项证明 `S-001`–`S-035` 每条推导规则的声音性，并用 35 个真实缺陷变异体证实每条定理都能精准击杀回归。
- **TLA+ / TLC 协议模型检测**（`verification/ClaimsCacheProtocol.tla`）：7 条不变量、`queue=0`，捕获 4/4 植入变异体（含 `CertBindsAllSpecs`、`VerifyCertDetectsTampering`、`CrossCheckDisagreementFailsClosed`）。
- **65 个核心标准库模块形式化锁验证**（`test/stdlib_verify.lock`）：共 **281 条 `SMT-Verified` 核心契约**横跨 99 个目标组，每次编译器 CI 构建均在零外部依赖 `--solver builtin` 上回归验证（包含 `math.checked`、`math.geom2d`、`math.interp` SOS `smoothstep`、`math.kalman` 卡尔曼收缩、`security.rbac` `~x` 掩码、`collections.ringbuf`、`storage.wal`、`resilience`、`diag.pprof` 比例缩放等）。
- **显式声明 TCB 边界**：主机 C 编译器、操作系统内核、硬件栈上限以及 `k claims` 明确列出的 `extern` FFI 函数均透明归类为信任假设，绝不掩盖。

下一步阅读：[04 · KBoot 中的形式化工程实践：38 个 `checkfree` 内核与 TLA+ 双轨闭环](kboot-formal-architecture.md)。
