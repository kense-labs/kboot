"""KUI-native interactive internals labs for KBoot documentation (aligned with klang byte_by_byte)."""
import html
import re


def _t(zh, zh_s, en_s):
    return zh_s if zh else en_s


def render_lab_cache_line(zh=False):
    lang = "zh" if zh else "en"
    return f"""<figure class="k-bbb-fig k-lab-fig" data-kb-lab="cache_line" data-lang="{lang}">
  <div class="k-bbb-fig-bar">
    <span class="k-bbb-fig-label">{_t(zh, '64B 缓存行与伪共享模拟器 · pool_create_raw', '64B Cache Line & False Sharing Simulator · pool_create_raw')}</span>
    <div class="k-bbb-fig-actions">
      <button type="button" class="k-bbb-ctrl is-primary" data-cl-mode="kboot">{_t(zh, 'KBoot 64B 步长隔离', 'KBoot 64B Stride')}</button>
      <button type="button" class="k-bbb-ctrl" data-cl-mode="packed">{_t(zh, '朴素紧邻 (伪共享)', 'Naive Packed (8B)')}</button>
      <button type="button" class="k-bbb-ctrl" data-cl-burst>{_t(zh, '▶ 4 核原子并发', '▶ 4-Core Burst')}</button>
      <button type="button" class="k-bbb-ctrl" data-cl-step>{_t(zh, '+ 单步写入', '+ Step')}</button>
      <button type="button" class="k-bbb-ctrl" data-cl-reset>{_t(zh, '重置', 'Reset')}</button>
    </div>
  </div>
  <div class="k-lab-body">
    <div class="k-lab-cores" data-cl-cores></div>
    <div class="k-lab-lines" data-cl-lines></div>
    <div class="k-lab-log" data-cl-log></div>
  </div>
  <figcaption class="k-bbb-figcap">
    <span data-cl-cap>{_t(zh, '切换布局后点击「4 核原子并发」：观察 4 个 Worker 写入同一 64B 缓存行引发的 MESI RFO 抖动 vs KBoot <code>(wid + 1) * 64</code> 零竞争独占。', 'Switch layout and click 4-Core Burst to compare cross-core MESI RFO invalidations on a shared 64B line vs KBoot <code>(wid + 1) * 64</code> isolation.')}</span>
    <span class="k-bbb-fig-stat" data-cl-stat>RFO: 0 · ~1.2 ns/op</span>
  </figcaption>
</figure>"""


def render_lab_prefix8(zh=False):
    lang = "zh" if zh else "en"
    return f"""<figure class="k-bbb-fig k-lab-fig" data-kb-lab="prefix8" data-lang="{lang}">
  <div class="k-bbb-fig-bar">
    <span class="k-bbb-fig-label">{_t(zh, 'Prefix8 单指令 u64 路由匹配器 · kboot-http (80.13M ops/s)', 'Prefix8 Single-Instruction u64 Router · kboot-http (80.13M ops/s)')}</span>
    <div class="k-bbb-fig-actions">
      <button type="button" class="k-bbb-ctrl is-primary" data-p8-preset="/v1/orders/ord_42">/v1/orders/ord_42</button>
      <button type="button" class="k-bbb-ctrl" data-p8-preset="/v1/orders">/v1/orders</button>
      <button type="button" class="k-bbb-ctrl" data-p8-preset="/v1/health">/v1/health</button>
      <button type="button" class="k-bbb-ctrl" data-p8-preset="/v1/users/u9/roles">/v1/users/u9/roles</button>
      <button type="button" class="k-bbb-ctrl" data-p8-preset="/metrics">/metrics</button>
    </div>
  </div>
  <div class="k-lab-body">
    <div class="k-lab-input-row">
      <label class="k-lab-input-lbl">GET</label>
      <input type="text" class="k-lab-input" data-p8-input value="/v1/orders/ord_42" spellcheck="false" autocomplete="off" aria-label="HTTP request path">
    </div>
    <div class="k-lab-p8-reg" data-p8-reg></div>
    <div class="k-lab-p8-table" data-p8-table></div>
  </div>
  <figcaption class="k-bbb-figcap">
    <span data-p8-cap>{_t(zh, '输入任意路径：前 8 字节打包为小端 <code>u64</code>，单条 <code>CMP</code> 指令立即筛掉不匹配路由，零堆分配。', 'Type any HTTP path: its first 8 bytes pack into one little-endian <code>u64</code> so a single <code>CMP</code> rejects non-matching routes with zero allocations.')}</span>
    <span class="k-bbb-fig-stat" data-p8-stat>1 CMP · 0 allocs</span>
  </figcaption>
</figure>"""


def render_lab_coroutine_unwind(zh=False):
    lang = "zh" if zh else "en"
    return f"""<figure class="k-bbb-fig k-lab-fig" data-kb-lab="coroutine_unwind" data-lang="{lang}">
  <div class="k-bbb-fig-bar">
    <span class="k-bbb-fig-label">{_t(zh, '无栈协程取消与 LIFO using/dispose() 展开 · AsyncTaskCancelDispose.tla', 'Stackless Coroutine Cancel & LIFO using/dispose() Unwind · AsyncTaskCancelDispose.tla')}</span>
    <div class="k-bbb-fig-actions">
      <button type="button" class="k-bbb-ctrl is-primary" data-co-run="normal">{_t(zh, '▶ 正常提交', '▶ Normal Commit')}</button>
      <button type="button" class="k-bbb-ctrl" data-co-run="cancel_db">{_t(zh, '⚡ await #2 取消 (PG)', '⚡ Cancel @ PG await')}</button>
      <button type="button" class="k-bbb-ctrl" data-co-run="cancel_rpc">{_t(zh, '⚡ await #3 取消 (RPC)', '⚡ Cancel @ RPC await')}</button>
      <button type="button" class="k-bbb-ctrl" data-co-step>{_t(zh, '+ 单步', '+ Step')}</button>
      <button type="button" class="k-bbb-ctrl" data-co-reset>{_t(zh, '重置', 'Reset')}</button>
    </div>
  </div>
  <div class="k-lab-body k-lab-co-grid">
    <div class="k-lab-co-col">
      <div class="k-lab-subhdr">{_t(zh, '协程状态机执行步骤', 'Coroutine Execution Trace')}</div>
      <div class="k-lab-co-steps" data-co-steps></div>
    </div>
    <div class="k-lab-co-col">
      <div class="k-lab-subhdr">{_t(zh, '活跃 using 守卫栈 (严格 LIFO)', 'Active using Guard Stack (Strict LIFO)')}</div>
      <div class="k-lab-co-stack" data-co-stack></div>
      <div class="k-lab-invs" data-co-invs></div>
    </div>
  </div>
  <figcaption class="k-bbb-figcap">
    <span data-co-cap>{_t(zh, '触发任意 <code>await</code> 挂起点取消：所有已获取的守卫按严格逆序自动执行幂等 <code>dispose()</code>，未提交事务必回滚。', 'Trigger cancellation at any <code>await</code> suspension point: all acquired guards execute idempotent <code>dispose()</code> in strict LIFO order.')}</span>
    <span class="k-bbb-fig-stat" data-co-stat>Leaks: 0 · LIFO ✓</span>
  </figcaption>
</figure>"""


def render_lab_lut_validate(zh=False):
    lang = "zh" if zh else "en"
    return f"""<figure class="k-bbb-fig k-lab-fig" data-kb-lab="lut_validate" data-lang="{lang}">
  <div class="k-bbb-fig-bar">
    <span class="k-bbb-fig-label">{_t(zh, '无分支 128B ASCII 位掩码 LUT 校验器 · checkfree fn (32.11M ops/s)', 'Branchless 128B ASCII Bitmask LUT Validator · checkfree fn (32.11M ops/s)')}</span>
    <div class="k-bbb-fig-actions">
      <button type="button" class="k-bbb-ctrl is-primary" data-lut-rule="email">@Email</button>
      <button type="button" class="k-bbb-ctrl" data-lut-rule="slug">@Slug</button>
      <button type="button" class="k-bbb-ctrl" data-lut-rule="uuid">@Uuid</button>
      <button type="button" class="k-bbb-ctrl" data-lut-rule="sql">is_safe_sql_ident</button>
      <button type="button" class="k-bbb-ctrl" data-lut-scan>{_t(zh, '▶ 逐字节扫描', '▶ Scan Bytes')}</button>
    </div>
  </div>
  <div class="k-lab-body">
    <div class="k-lab-input-row">
      <label class="k-lab-input-lbl" data-lut-badge>@Email</label>
      <input type="text" class="k-lab-input" data-lut-input value="roy@kense.ai" spellcheck="false" autocomplete="off" aria-label="Validation input string">
      <button type="button" class="k-bbb-ctrl" data-lut-bad>{_t(zh, '注入非法字符', 'Inject Bad Input')}</button>
    </div>
    <div class="k-lab-lut-chars" data-lut-chars></div>
    <div class="k-lab-lut-table" data-lut-table></div>
    <div class="k-lab-log" data-lut-log></div>
  </div>
  <figcaption class="k-bbb-figcap">
    <span data-lut-cap>{_t(zh, '整张 <code>VAL_ASCII_MASK[128]</code> 仅占 2 条 L1d 缓存行（128 B）；单次查表 <code>(LUT[c] &amp; mask) != 0</code>，0 越界检查。', '<code>VAL_ASCII_MASK[128]</code> fits in exactly 2 L1d cache lines (128 B); each byte runs <code>(LUT[c] &amp; mask) != 0</code> with 0 bounds checks.')}</span>
    <span class="k-bbb-fig-stat" data-lut-stat>200 Valid · 0 bounds checks</span>
  </figcaption>
</figure>"""


def render_lab_tla_lease_fence(zh=False):
    lang = "zh" if zh else "en"
    return f"""<figure class="k-bbb-fig k-lab-fig" data-kb-lab="tla_lease_fence" data-lang="{lang}">
  <div class="k-bbb-fig-bar">
    <span class="k-bbb-fig-label">{_t(zh, 'TLA+ 租约围栏与僵尸 Worker 拦截模拟器 · JobQueueLease.tla', 'TLA+ Lease-Epoch Fencing & Zombie Worker Simulator · JobQueueLease.tla')}</span>
    <div class="k-bbb-fig-actions">
      <button type="button" class="k-bbb-ctrl is-primary" data-lf-replay>{_t(zh, '▶ 完整竞态回放', '▶ Replay Race')}</button>
      <button type="button" class="k-bbb-ctrl" data-lf-next>{_t(zh, '+ 下一步事件', '+ Next Event')}</button>
      <button type="button" class="k-bbb-ctrl" data-lf-reset>{_t(zh, '重置', 'Reset')}</button>
    </div>
  </div>
  <div class="k-lab-body">
    <div class="k-lab-lf-actors" data-lf-actors></div>
    <div class="k-lab-lf-sql" data-lf-sql></div>
    <div class="k-lab-invs" data-lf-invs></div>
  </div>
  <figcaption class="k-bbb-figcap">
    <span data-lf-cap>{_t(zh, '模拟 Worker A 遭遇 GC/网络停顿后租约过期、Worker B 以 <code>lease_epoch=2</code> 接管，僵尸 Worker A 延迟 ACK 被 SQL 围栏严格拒绝。', 'Simulate Worker A pausing past lease expiry while Worker B claims <code>lease_epoch=2</code>; Zombie A’s stale ACK is rejected by the SQL epoch fence.')}</span>
    <span class="k-bbb-fig-stat" data-lf-stat>Step 0 / 5 · epoch=0</span>
  </figcaption>
</figure>"""


def render_lab_k_verify_gate(zh=False):
    lang = "zh" if zh else "en"
    return f"""<figure class="k-bbb-fig k-lab-fig" data-kb-lab="k_verify_gate" data-lang="{lang}">
  <div class="k-bbb-fig-bar">
    <span class="k-bbb-fig-label">{_t(zh, 'K 原生三阶段数学证明门禁模拟器 · k verify --solver builtin', 'K Native 3-Phase Mathematical Proof Gate · k verify --solver builtin')}</span>
    <div class="k-bbb-fig-actions">
      <button type="button" class="k-bbb-ctrl is-primary" data-kv-case="valid">{_t(zh, '合法契约 (通过)', 'Valid Contract')}</button>
      <button type="button" class="k-bbb-ctrl" data-kv-case="vacuous">{_t(zh, '矛盾前提 (Vacuous)', 'Vacuous Precond')}</button>
      <button type="button" class="k-bbb-ctrl" data-kv-case="weak">{_t(zh, '水契约 (Weak-Spec)', 'Weak-Spec')}</button>
      <button type="button" class="k-bbb-ctrl" data-kv-case="overflow">{_t(zh, '溢出反例 (i64)', 'i64 Overflow')}</button>
      <button type="button" class="k-bbb-ctrl" data-kv-run>{_t(zh, '▶ 运行三阶段证明', '▶ Run 3 Phases')}</button>
    </div>
  </div>
  <div class="k-lab-body">
    <pre class="k-lab-kv-code" data-kv-code></pre>
    <div class="k-lab-kv-phases" data-kv-phases></div>
    <div class="k-lab-log" data-kv-log></div>
  </div>
  <figcaption class="k-bbb-figcap">
    <span data-kv-cap>{_t(zh, '切换 4 种真实契约案例：依次演示阶段 1 见证检测（<code>K_WITNESS</code>）、阶段 2 植入变异体（<code>K_MUTANT</code>）与阶段 3 全域证明（<code>K_PROOF</code>）。', 'Switch across 4 contract scenarios to watch Phase 1 Witness (<code>K_WITNESS</code>), Phase 2 Planted Mutant (<code>K_MUTANT</code>), and Phase 3 Universal Proof (<code>K_PROOF</code>).')}</span>
    <span class="k-bbb-fig-stat" data-kv-stat>Ready · --solver builtin</span>
  </figcaption>
</figure>"""


LAB_RENDERERS = {
    "cache_line": render_lab_cache_line,
    "prefix8": render_lab_prefix8,
    "coroutine_unwind": render_lab_coroutine_unwind,
    "lut_validate": render_lab_lut_validate,
    "tla_lease_fence": render_lab_tla_lease_fence,
    "k_verify_gate": render_lab_k_verify_gate,
}

_LAB_TAG_RE = re.compile(r"<!--\s*KB_LAB:([a-z0-9_]+)\s*-->")


def replace_lab_placeholders(raw_html, zh=False):
    """Replace <!-- KB_LAB:<id> --> markers with KUI-native interactive lab HTML."""
    if "KB_LAB:" not in raw_html:
        return raw_html, False

    found = [False]

    def repl(m):
        fn = LAB_RENDERERS.get(m.group(1))
        if not fn:
            return m.group(0)
        found[0] = True
        return fn(zh=zh)

    return _LAB_TAG_RE.sub(repl, raw_html), found[0]
