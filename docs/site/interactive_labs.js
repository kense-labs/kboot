/* KBoot Interactive Internals Labs — KUI-Native Zero-Dependency Simulators */
(function () {
  "use strict";

  var reducedMotion =
    window.matchMedia &&
    window.matchMedia("(prefers-reduced-motion: reduce)").matches;

  function el(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text !== undefined) e.textContent = text;
    return e;
  }

  function hex2(n) {
    return (n & 0xff).toString(16).toUpperCase().padStart(2, "0");
  }

  /* =========================================================================
   * 1. 64B Cache Line & False Sharing Simulator (pool_create_raw)
   * ========================================================================= */
  function initCacheLine(root) {
    var zh = root.getAttribute("data-lang") === "zh";
    var coresEl = root.querySelector("[data-cl-cores]");
    var linesEl = root.querySelector("[data-cl-lines]");
    var logEl = root.querySelector("[data-cl-log]");
    var statEl = root.querySelector("[data-cl-stat]");
    var modeBtns = root.querySelectorAll("[data-cl-mode]");
    var btnBurst = root.querySelector("[data-cl-burst]");
    var btnStep = root.querySelector("[data-cl-step]");
    var btnReset = root.querySelector("[data-cl-reset]");
    if (!coresEl || !linesEl || !logEl || !statEl) return;

    var mode = "kboot"; // "kboot" | "packed"
    var counts = [0, 0, 0, 0];
    var ownerOfShared = -1;
    var rfoCount = 0;
    var ops = 0;
    var nextCore = 0;
    var timer = null;

    function stop() {
      if (timer) {
        clearInterval(timer);
        timer = null;
      }
      if (btnBurst) btnBurst.textContent = zh ? "▶ 4 核原子并发" : "▶ 4-Core Burst";
    }

    function render(activeCore, rfoHappened) {
      coresEl.innerHTML = "";
      for (var c = 0; c < 4; c++) {
        var state = "E";
        if (mode === "packed") {
          if (ownerOfShared === -1) state = "E";
          else state = ownerOfShared === c ? "M" : "I";
        } else {
          state = counts[c] > 0 ? "M" : "E";
        }
        var card = el(
          "div",
          "k-lab-core" +
            (activeCore === c ? " is-active" : "") +
            (mode === "packed" && rfoHappened && ownerOfShared !== c ? " is-inv" : "")
        );
        card.innerHTML =
          '<div class="k-lab-core-top"><strong>Core ' + c + '</strong>' +
          '<span class="k-lab-mesi is-' + state.toLowerCase() + '">MESI: ' + state + '</span></div>' +
          '<div class="k-lab-core-val"><code>worker[' + c + '] = ' + counts[c] + '</code></div>';
        coresEl.appendChild(card);
      }

      linesEl.innerHTML = "";
      if (mode === "packed") {
        var row = el("div", "k-lab-cline" + (rfoHappened ? " is-rfo" : ""));
        var hdr = el("div", "k-lab-cline-hdr");
        hdr.innerHTML =
          '<span><strong>Line 0</strong> · <code>0x0000..0x003F</code> (64 B)</span>' +
          '<span class="k-lab-badge is-warn">' +
          (zh ? "4 核共享同一缓存行！" : "ALL 4 CORES SHARE 1 LINE!") +
          "</span>";
        row.appendChild(hdr);
        var slots = el("div", "k-lab-cslots");
        for (var s = 0; s < 8; s++) {
          var isW = s < 4;
          var cls = "k-bbb-cell k-lab-slot " + (isW ? (activeCore === s ? "is-sp" : "is-h") : "is-e");
          var txt = isW ? "W" + s + ":" + counts[s] : "pad";
          var cell = el("span", cls, txt);
          cell.title = "offset +0x" + hex2(s * 8) + " (8 B)";
          slots.appendChild(cell);
        }
        row.appendChild(slots);
        linesEl.appendChild(row);
      } else {
        for (var ln = 0; ln < 4; ln++) {
          var base = (ln + 1) * 64;
          var crow = el("div", "k-lab-cline" + (activeCore === ln ? " is-hit" : ""));
          var chdr = el("div", "k-lab-cline-hdr");
          chdr.innerHTML =
            '<span><strong>Line ' + (ln + 1) + '</strong> · <code>0x' +
            base.toString(16).toUpperCase().padStart(4, "0") +
            "</code> (64 B)</span>" +
            '<span class="k-lab-badge is-ok">' +
            (zh ? "Core " + ln + " 独占 L1d" : "Core " + ln + " Exclusive L1d") +
            "</span>";
          crow.appendChild(chdr);
          var cslots = el("div", "k-lab-cslots");
          for (var j = 0; j < 8; j++) {
            var isCtr = j === 0;
            var sc = "k-bbb-cell k-lab-slot " + (isCtr ? (activeCore === ln ? "is-sp" : "is-h") : "is-e");
            var cell2 = el("span", sc, isCtr ? "W" + ln + ":" + counts[ln] : "56B pad");
            if (j > 0) cell2.textContent = "··";
            cell2.title = "offset +0x" + hex2(j * 8) + " (8 B)";
            cslots.appendChild(cell2);
          }
          crow.appendChild(cslots);
          linesEl.appendChild(crow);
        }
      }

      var nsPerOp = mode === "packed" ? (ops > 0 ? (1.2 + (rfoCount / ops) * 48.0).toFixed(1) : "48.0") : "1.2";
      statEl.textContent =
        "ops: " + ops + " · RFO: " + rfoCount + " · ~" + nsPerOp + " ns/op";

      if (activeCore < 0) {
        logEl.textContent = zh
          ? (mode === "packed"
              ? "朴素紧邻布局：worker[0..3] 挤在 Line 0（0x00..0x1F），任意核心写入都会使其他 3 核缓存行失效（MESI → I）。"
              : "KBoot 布局：pool_create_raw 以 (wid + 1) * 64 字节步长对齐，4 个核心各自独占一条 64B 缓存行，0 跨核 RFO。")
          : (mode === "packed"
              ? "Naive packed layout: worker[0..3] share Line 0 (0x00..0x1F); every write triggers cross-core MESI invalidations."
              : "KBoot layout: pool_create_raw pads each worker at (wid + 1) * 64 bytes; all 4 cores stay Modified/Exclusive in L1d with 0 RFOs.");
      } else if (mode === "packed" && rfoHappened) {
        logEl.textContent = zh
          ? "Core " + activeCore + " 执行 atomic_add → 触发 MESI RFO 广播，强迫原持有核写回并使其他 3 核 Line 0 失效（~45 ns 停顿）！"
          : "Core " + activeCore + " atomic_add → MESI RFO steals Line 0, invalidating the other 3 cores (~45 ns stall)!";
      } else {
        logEl.textContent = zh
          ? "Core " + activeCore + " 命中本地 L1d（Line " + (activeCore + 1) + "，MESI=M），零总线事务（~1.2 ns）。"
          : "Core " + activeCore + " L1d hit on exclusive Line " + (activeCore + 1) + " (MESI=M), zero bus RFO (~1.2 ns).";
      }
    }

    function step() {
      var c = nextCore;
      nextCore = (nextCore + 1) % 4;
      counts[c] += 1;
      ops += 1;
      var rfo = false;
      if (mode === "packed") {
        if (ownerOfShared !== -1 && ownerOfShared !== c) {
          rfo = true;
          rfoCount += 1;
        }
        ownerOfShared = c;
      }
      render(c, rfo);
    }

    function reset() {
      stop();
      counts = [0, 0, 0, 0];
      ownerOfShared = -1;
      rfoCount = 0;
      ops = 0;
      nextCore = 0;
      render(-1, false);
    }

    modeBtns.forEach(function (b) {
      b.addEventListener("click", function () {
        mode = b.getAttribute("data-cl-mode");
        modeBtns.forEach(function (x) {
          x.classList.toggle("is-primary", x === b);
        });
        reset();
      });
    });

    if (btnStep) btnStep.addEventListener("click", function () { stop(); step(); });
    if (btnReset) btnReset.addEventListener("click", reset);
    if (btnBurst) {
      btnBurst.addEventListener("click", function () {
        if (timer) { stop(); return; }
        btnBurst.textContent = zh ? "⏸ 暂停" : "⏸ Pause";
        var ticks = 0;
        timer = setInterval(function () {
          step();
          ticks += 1;
          if (ticks >= 16) stop();
        }, reducedMotion ? 450 : 240);
      });
    }

    render(-1, false);
  }

  /* =========================================================================
   * 2. Prefix8 Single-Instruction u64 Route Matcher (kboot-http)
   * ========================================================================= */
  function initPrefix8(root) {
    var zh = root.getAttribute("data-lang") === "zh";
    var input = root.querySelector("[data-p8-input]");
    var regEl = root.querySelector("[data-p8-reg]");
    var tblEl = root.querySelector("[data-p8-table]");
    var statEl = root.querySelector("[data-p8-stat]");
    var presets = root.querySelectorAll("[data-p8-preset]");
    if (!input || !regEl || !tblEl || !statEl) return;

    var ROUTES = [
      { method: "GET", pattern: "/v1/health", handler: "kboot_routes::health", prefix: "/v1/heal", spec: 200 },
      { method: "GET", pattern: "/v1/orders", handler: "kboot_routes::list_orders", prefix: "/v1/orde", spec: 200 },
      { method: "GET", pattern: "/v1/orders/{id}", handler: "kboot_routes::get_order", prefix: "/v1/orde", spec: 210 },
      { method: "GET", pattern: "/v1/users/{id}/roles", handler: "kboot_routes::user_roles", prefix: "/v1/user", spec: 310 },
      { method: "GET", pattern: "/metrics", handler: "kboot_routes::metrics", prefix: "/metrics", spec: 100 },
    ];

    function packPrefix8(str) {
      var bytes = [];
      for (var i = 0; i < 8; i++) {
        bytes.push(i < str.length ? str.charCodeAt(i) & 0xff : 0);
      }
      // Build little-endian 64-bit hex string (byte 7 .. byte 0)
      var hex = "0x";
      for (var j = 7; j >= 0; j--) hex += hex2(bytes[j]);
      return { bytes: bytes, hex: hex };
    }

    function matchRoute(path, pattern) {
      var ps = path.split("/").filter(Boolean);
      var rs = pattern.split("/").filter(Boolean);
      if (ps.length !== rs.length) return null;
      var params = {};
      for (var i = 0; i < rs.length; i++) {
        if (rs[i][0] === "{" && rs[i][rs[i].length - 1] === "}") {
          params[rs[i].slice(1, -1)] = ps[i];
        } else if (rs[i] !== ps[i]) {
          return null;
        }
      }
      return params;
    }

    function render() {
      var path = input.value || "/";
      var p8 = packPrefix8(path);

      regEl.innerHTML = "";
      var strip = el("div", "k-bbb-strip-row");
      var cells = el("div", "k-bbb-cells");
      for (var i = 0; i < 8; i++) {
        var ch = i < path.length ? path[i] : "∅";
        var cell = el("span", "k-bbb-cell " + (i < path.length ? "is-h" : "is-e"));
        cell.innerHTML = '<span>' + (ch === "<" ? "&lt;" : ch) + '</span>';
        cell.title = "byte[" + i + "] = 0x" + hex2(p8.bytes[i]);
        cells.appendChild(cell);
      }
      var regBox = el("div", "k-lab-regval");
      regBox.innerHTML =
        '<span class="k-lab-reglbl">' + (zh ? "单寄存器 LE u64:" : "Single LE u64 reg:") + '</span>' +
        '<code>' + p8.hex + '</code>';
      strip.appendChild(cells);
      strip.appendChild(regBox);
      regEl.appendChild(strip);

      tblEl.innerHTML = "";
      var matchedRoute = null;
      var cmpCount = 0;
      var fastRejects = 0;

      ROUTES.forEach(function (r) {
        var rp8 = packPrefix8(r.prefix);
        var p8Hit = rp8.hex === p8.hex;
        cmpCount += 1;
        var params = p8Hit ? matchRoute(path, r.pattern) : null;
        var isHit = params !== null;
        if (!p8Hit) fastRejects += 1;
        if (isHit && !matchedRoute) matchedRoute = { route: r, params: params };

        var row = el("div", "k-lab-p8-row" + (isHit ? " is-hit" : (p8Hit ? " is-check" : " is-skip")));
        var badge = isHit
          ? '<span class="k-lab-badge is-ok">' + (zh ? "✓ 命中" : "✓ MATCH") + "</span>"
          : (p8Hit
              ? '<span class="k-lab-badge">' + (zh ? "u64 相等 → 段数不符" : "u64 eq → seg miss") + "</span>"
              : '<span class="k-lab-badge is-muted">' + (zh ? "1 条 CMP 跳过" : "1-CMP skip") + "</span>");
        var paramTxt = isHit && Object.keys(params).length
          ? " · params=" + JSON.stringify(params)
          : "";
        row.innerHTML =
          '<span class="k-lab-p8-pat"><code>' + r.pattern + '</code></span>' +
          '<span class="k-lab-p8-u64"><code>' + rp8.hex + '</code></span>' +
          '<span class="k-lab-p8-fn"><code>' + r.handler + paramTxt + '</code></span>' +
          badge;
        tblEl.appendChild(row);
      });

      statEl.textContent = matchedRoute
        ? (zh
            ? "命中 " + matchedRoute.route.handler + " · " + fastRejects + " 条路由 1-CMP 跳过 · 0 分配"
            : "Matched " + matchedRoute.route.handler + " · " + fastRejects + " skipped in 1 CMP · 0 allocs")
        : (zh
            ? "404 Not Found · " + fastRejects + "/" + cmpCount + " 条路由 1-CMP 拒绝"
            : "404 Not Found · " + fastRejects + "/" + cmpCount + " rejected in 1 CMP");
    }

    input.addEventListener("input", render);
    presets.forEach(function (b) {
      b.addEventListener("click", function () {
        input.value = b.getAttribute("data-p8-preset");
        presets.forEach(function (x) { x.classList.toggle("is-primary", x === b); });
        render();
      });
    });

    render();
  }

  /* =========================================================================
   * 3. Coroutine & LIFO using/dispose() Cancellation Unwind
   * ========================================================================= */
  function initCoroutineUnwind(root) {
    var zh = root.getAttribute("data-lang") === "zh";
    var stepsEl = root.querySelector("[data-co-steps]");
    var stackEl = root.querySelector("[data-co-stack]");
    var invsEl = root.querySelector("[data-co-invs]");
    var statEl = root.querySelector("[data-co-stat]");
    var runBtns = root.querySelectorAll("[data-co-run]");
    var btnStep = root.querySelector("[data-co-step]");
    var btnReset = root.querySelector("[data-co-reset]");
    if (!stepsEl || !stackEl || !invsEl || !statEl) return;

    var SCENARIOS = {
      normal: [
        { label: zh ? "1. 接入连接：using var sock = accept_async()" : "1. Accept: using var sock = accept_async()", push: { id: "sock", name: "TcpSocket (fd=14)", state: "open" } },
        { label: zh ? "2. 租借连接：using var lease = await pool.acquire()" : "2. Acquire: using var lease = await pool.acquire()", push: { id: "lease", name: "PoolLease (gen=7)", state: "held" } },
        { label: zh ? "3. 开启事务：using var tx = tx_guard_begin(lease.db)" : "3. Begin TX: using var tx = tx_guard_begin(lease.db)", push: { id: "tx", name: "TxGuard (BEGIN)", state: "active" } },
        { label: zh ? "4. await PG INSERT + 提交 tx_guard_commit(tx)" : "4. await PG INSERT + tx_guard_commit(tx)", commitTx: true },
        { label: zh ? "5. 正常返回 → 逆序 LIFO 释放全部守卫" : "5. Return 201 → Strict LIFO dispose() unwind", unwindAll: true, cancelled: false },
      ],
      cancel_db: [
        { label: zh ? "1. 接入连接：using var sock = accept_async()" : "1. Accept: using var sock = accept_async()", push: { id: "sock", name: "TcpSocket (fd=14)", state: "open" } },
        { label: zh ? "2. 租借连接：using var lease = await pool.acquire()" : "2. Acquire: using var lease = await pool.acquire()", push: { id: "lease", name: "PoolLease (gen=7)", state: "held" } },
        { label: zh ? "3. 开启事务：using var tx = tx_guard_begin(lease.db)" : "3. Begin TX: using var tx = tx_guard_begin(lease.db)", push: { id: "tx", name: "TxGuard (BEGIN)", state: "active" } },
        { label: zh ? "4. ⚡ 客户端断开 / 超时：await PG 查询中途被取消！" : "4. ⚡ Client Disconnect / Timeout: Cancelled at PG await!", cancelPoint: true },
        { label: zh ? "5. LIFO 展开 #1：tx.dispose() → 自动 ROLLBACK！" : "5. LIFO Unwind #1: tx.dispose() → Auto ROLLBACK!", pop: "tx", action: "ROLLBACK" },
        { label: zh ? "6. LIFO 展开 #2：lease.dispose() → 归还干净连接池槽位" : "6. LIFO Unwind #2: lease.dispose() → Return clean pool slot", pop: "lease", action: "RETURN" },
        { label: zh ? "7. LIFO 展开 #3：sock.dispose() → close(fd=14)" : "7. LIFO Unwind #3: sock.dispose() → close(fd=14)", pop: "sock", action: "CLOSE" },
      ],
      cancel_rpc: [
        { label: zh ? "1. 接入连接：using var sock = accept_async()" : "1. Accept: using var sock = accept_async()", push: { id: "sock", name: "TcpSocket (fd=14)", state: "open" } },
        { label: zh ? "2. 租借连接：using var lease = await pool.acquire()" : "2. Acquire: using var lease = await pool.acquire()", push: { id: "lease", name: "PoolLease (gen=7)", state: "held" } },
        { label: zh ? "3. 认领任务：using var job = claim_job_guard(epoch=3)" : "3. Claim Job: using var job = claim_job_guard(epoch=3)", push: { id: "job", name: "JobLeaseGuard (epoch=3)", state: "running" } },
        { label: zh ? "4. ⚡ 下游 RPC 超时：tasks::timeout 取消协程！" : "4. ⚡ Upstream RPC Timeout: tasks::timeout cancels task!", cancelPoint: true },
        { label: zh ? "5. LIFO 展开 #1：job.dispose() → 立即释放租约回 pending" : "5. LIFO Unwind #1: job.dispose() → Release lease to pending", pop: "job", action: "RELEASE" },
        { label: zh ? "6. LIFO 展开 #2：lease.dispose() → 归还连接池" : "6. LIFO Unwind #2: lease.dispose() → Return to pool", pop: "lease", action: "RETURN" },
        { label: zh ? "7. LIFO 展开 #3：sock.dispose() → close(fd=14)" : "7. LIFO Unwind #3: sock.dispose() → close(fd=14)", pop: "sock", action: "CLOSE" },
      ],
    };

    var curKey = "cancel_db";
    var stepIdx = 0;
    var timer = null;

    function stop() {
      if (timer) { clearInterval(timer); timer = null; }
    }

    function computeState() {
      var steps = SCENARIOS[curKey];
      var stack = [];
      var disposed = [];
      var cancelled = false;
      for (var i = 0; i < stepIdx && i < steps.length; i++) {
        var st = steps[i];
        if (st.push) stack.push({ id: st.push.id, name: st.push.name, state: st.push.state });
        if (st.commitTx) {
          stack.forEach(function (g) { if (g.id === "tx") g.state = "committed"; });
        }
        if (st.cancelPoint) cancelled = true;
        if (st.pop) {
          for (var j = stack.length - 1; j >= 0; j--) {
            if (stack[j].id === st.pop) {
              var g = stack.splice(j, 1)[0];
              disposed.push({ name: g.name, action: st.action });
              break;
            }
          }
        }
        if (st.unwindAll) {
          while (stack.length) {
            var top = stack.pop();
            disposed.push({ name: top.name, action: top.state === "committed" ? "NOOP (committed)" : "DISPOSE" });
          }
        }
      }
      return { steps: steps, stack: stack, disposed: disposed, cancelled: cancelled };
    }

    function render() {
      var st = computeState();
      stepsEl.innerHTML = "";
      st.steps.forEach(function (s, idx) {
        var done = idx < stepIdx;
        var cur = idx === stepIdx - 1;
        var row = el(
          "div",
          "k-lab-step" +
            (done ? " is-done" : "") +
            (cur ? " is-cur" : "") +
            (s.cancelPoint && done ? " is-warn" : "")
        );
        row.textContent = s.label;
        stepsEl.appendChild(row);
      });

      stackEl.innerHTML = "";
      if (st.stack.length === 0 && st.disposed.length === 0) {
        stackEl.appendChild(el("div", "k-lab-empty", zh ? "点击上方场景开始演示" : "Click a scenario above to start"));
      } else {
        for (var i = st.stack.length - 1; i >= 0; i--) {
          var item = st.stack[i];
          var gEl = el("div", "k-lab-guard is-live");
          gEl.innerHTML = '<strong>' + item.name + '</strong><span class="k-lab-badge">' + item.state + '</span>';
          stackEl.appendChild(gEl);
        }
        st.disposed.forEach(function (d) {
          var dEl = el("div", "k-lab-guard is-disposed");
          dEl.innerHTML = '<span>' + d.name + '</span><span class="k-lab-badge is-ok">dispose() → ' + d.action + '</span>';
          stackEl.appendChild(dEl);
        });
      }

      var finished = stepIdx >= st.steps.length;
      invsEl.innerHTML =
        '<span class="k-lab-inv is-ok">ZeroResourceLeak ' + (finished ? "✓ (0)" : "·") + '</span>' +
        '<span class="k-lab-inv is-ok">StrictLIFOOrder ✓</span>' +
        '<span class="k-lab-inv is-ok">AtMostOnceDispose ✓</span>';

      statEl.textContent =
        "Step " + stepIdx + "/" + st.steps.length +
        " · Live Guards: " + st.stack.length +
        (finished ? (zh ? " · 零泄漏 ✓" : " · 0 leaks ✓") : "");
    }

    function playScenario(key) {
      stop();
      curKey = key;
      stepIdx = 0;
      runBtns.forEach(function (b) {
        b.classList.toggle("is-primary", b.getAttribute("data-co-run") === key);
      });
      render();
      timer = setInterval(function () {
        if (stepIdx < SCENARIOS[curKey].length) {
          stepIdx += 1;
          render();
        } else {
          stop();
        }
      }, reducedMotion ? 700 : 520);
    }

    runBtns.forEach(function (b) {
      b.addEventListener("click", function () { playScenario(b.getAttribute("data-co-run")); });
    });
    if (btnStep) {
      btnStep.addEventListener("click", function () {
        stop();
        if (stepIdx >= SCENARIOS[curKey].length) stepIdx = 0;
        stepIdx += 1;
        render();
      });
    }
    if (btnReset) {
      btnReset.addEventListener("click", function () {
        stop();
        stepIdx = 0;
        render();
      });
    }

    stepIdx = SCENARIOS[curKey].length;
    render();
  }

  /* =========================================================================
   * 4. Branchless 128B ASCII Bitmask LUT Validator (checkfree fn)
   * ========================================================================= */
  function initLutValidate(root) {
    var zh = root.getAttribute("data-lang") === "zh";
    var input = root.querySelector("[data-lut-input]");
    var badgeEl = root.querySelector("[data-lut-badge]");
    var charsEl = root.querySelector("[data-lut-chars]");
    var tblEl = root.querySelector("[data-lut-table]");
    var logEl = root.querySelector("[data-lut-log]");
    var statEl = root.querySelector("[data-lut-stat]");
    var ruleBtns = root.querySelectorAll("[data-lut-rule]");
    var btnScan = root.querySelector("[data-lut-scan]");
    var btnBad = root.querySelector("[data-lut-bad]");
    if (!input || !charsEl || !tblEl || !logEl || !statEl) return;

    // Bit definitions matching kboot-validation VAL_ASCII_MASK[128]
    // 0x01: digit, 0x02: lower, 0x04: upper, 0x08: '-', 0x10: '_', 0x20: email_extra (.+@), 0x40: hex
    var LUT = new Uint8Array(128);
    for (var i = 0; i < 128; i++) {
      var m = 0;
      if (i >= 48 && i <= 57) m |= 0x01 | 0x40;
      if (i >= 97 && i <= 122) m |= 0x02;
      if (i >= 65 && i <= 90) m |= 0x04;
      if ((i >= 97 && i <= 102) || (i >= 65 && i <= 70)) m |= 0x40;
      if (i === 45) m |= 0x08;
      if (i === 95) m |= 0x10;
      if (i === 46 || i === 43 || i === 64) m |= 0x20;
      LUT[i] = m;
    }

    var RULES = {
      email: { name: "@Email", mask: 0x01 | 0x02 | 0x04 | 0x08 | 0x10 | 0x20, sample: "roy@kense.ai", bad: "roy@kense;DROP" },
      slug: { name: "@Slug", mask: 0x01 | 0x02 | 0x08, sample: "kboot-v1-ga", bad: "KBoot_Upper!" },
      uuid: { name: "@Uuid", mask: 0x40 | 0x08, sample: "550e8400-e29b-41d4-a716-446655440000", bad: "550e8400-zzzz-41d4" },
      sql: { name: "is_safe_sql_ident", mask: 0x01 | 0x02 | 0x04 | 0x10, sample: "customer_email", bad: "orders; DROP TABLE" },
    };

    var ruleKey = "email";
    var cursor = -1;
    var timer = null;

    function stop() {
      if (timer) { clearInterval(timer); timer = null; }
    }

    function render() {
      var rule = RULES[ruleKey];
      var s = input.value || "";
      if (badgeEl) badgeEl.textContent = rule.name;

      var allOk = s.length > 0;
      var firstFail = -1;
      var activeByte = -1;

      charsEl.innerHTML = "";
      var strip = el("div", "k-bbb-cells k-lab-wrap-cells");
      for (var i = 0; i < s.length; i++) {
        var code = s.charCodeAt(i);
        var ok = code < 128 && (LUT[code] & rule.mask) !== 0;
        if (!ok && firstFail === -1) { firstFail = i; allOk = false; }
        if (i === cursor) activeByte = code;
        var cls = "k-bbb-cell " + (i === cursor ? "is-sp" : (ok ? "is-ch" : "is-bad"));
        var cell = el("span", cls, s[i] === " " ? "␣" : s[i]);
        cell.title = "'" + s[i] + "' = 0x" + hex2(code) + (ok ? " ✓" : " ✗");
        strip.appendChild(cell);
      }
      charsEl.appendChild(strip);

      // Render compact 2-cache-line (64 + 64 = 128B) ASCII LUT grid
      tblEl.innerHTML = "";
      for (var lineIdx = 0; lineIdx < 2; lineIdx++) {
        var row = el("div", "k-lab-lut-line");
        row.appendChild(el("span", "k-lab-lut-lbl", "L1d #" + lineIdx + " (0x" + hex2(lineIdx * 64) + "..0x" + hex2(lineIdx * 64 + 63) + ")"));
        var grid = el("div", "k-lab-lut-grid");
        for (var b = lineIdx * 64; b < (lineIdx + 1) * 64; b++) {
          var allowed = (LUT[b] & rule.mask) !== 0;
          var isCur = b === activeByte;
          var dot = el("span", "k-lab-lut-dot" + (allowed ? " is-on" : "") + (isCur ? " is-cur" : ""));
          dot.title = "0x" + hex2(b) + (b >= 32 && b < 127 ? " '" + String.fromCharCode(b) + "'" : "") + " mask=0x" + hex2(LUT[b]);
          grid.appendChild(dot);
        }
        row.appendChild(grid);
        tblEl.appendChild(row);
      }

      if (cursor >= 0 && cursor < s.length) {
        var c = s.charCodeAt(cursor);
        var lval = c < 128 ? LUT[c] : 0;
        var pass = c < 128 && (lval & rule.mask) !== 0;
        logEl.textContent =
          "idx=" + cursor + " · c='" + s[cursor] + "' (0x" + hex2(c) + ") · " +
          "(VAL_ASCII_MASK[0x" + hex2(c) + "] = 0x" + hex2(lval) + ") & 0x" + hex2(rule.mask) +
          " → " + (pass ? "PASS ✓" : "REJECT 422 ✗");
      } else if (allOk) {
        logEl.textContent = zh
          ? "全部 " + s.length + " 字节通过无分支位掩码查表（0 越界检查，0 字符范围分支）。"
          : "All " + s.length + " bytes passed branchless LUT lookup (0 bounds checks, 0 range branches).";
      } else {
        logEl.textContent = zh
          ? "在第 " + firstFail + " 字节 '" + s[firstFail] + "' 触发拒绝 → RFC 422 ValidationError（零正则回溯）。"
          : "Rejected at byte " + firstFail + " ('" + s[firstFail] + "') → RFC 422 ValidationError (zero regex backtracking).";
      }

      statEl.textContent = allOk
        ? (zh ? "✓ 合法 · 128 B LUT · 0 越界检查" : "✓ Valid · 128 B LUT · 0 bounds checks")
        : (zh ? "✗ 422 拒绝 @ 字节 " + firstFail : "✗ 422 Reject @ byte " + firstFail);
    }

    ruleBtns.forEach(function (b) {
      b.addEventListener("click", function () {
        stop();
        ruleKey = b.getAttribute("data-lut-rule");
        cursor = -1;
        input.value = RULES[ruleKey].sample;
        ruleBtns.forEach(function (x) { x.classList.toggle("is-primary", x === b); });
        render();
      });
    });

    if (btnBad) {
      btnBad.addEventListener("click", function () {
        stop();
        cursor = -1;
        input.value = RULES[ruleKey].bad;
        render();
      });
    }

    if (btnScan) {
      btnScan.addEventListener("click", function () {
        stop();
        cursor = 0;
        render();
        timer = setInterval(function () {
          var s = input.value || "";
          if (cursor + 1 < s.length) {
            cursor += 1;
            render();
          } else {
            stop();
          }
        }, reducedMotion ? 260 : 120);
      });
    }

    input.addEventListener("input", function () { stop(); cursor = -1; render(); });
    render();
  }

  /* =========================================================================
   * 5. TLA+ lease_epoch Fencing & Zombie Worker Simulator (JobQueueLease.tla)
   * ========================================================================= */
  function initTlaLeaseFence(root) {
    var zh = root.getAttribute("data-lang") === "zh";
    var actorsEl = root.querySelector("[data-lf-actors]");
    var sqlEl = root.querySelector("[data-lf-sql]");
    var invsEl = root.querySelector("[data-lf-invs]");
    var statEl = root.querySelector("[data-lf-stat]");
    var btnReplay = root.querySelector("[data-lf-replay]");
    var btnNext = root.querySelector("[data-lf-next]");
    var btnReset = root.querySelector("[data-lf-reset]");
    if (!actorsEl || !sqlEl || !invsEl || !statEl) return;

    var EVENTS = [
      {
        title: zh ? "初始态：任务 job_99 处于 pending（lease_epoch = 0）" : "Initial: job_99 is pending (lease_epoch = 0)",
        wA: { status: zh ? "空闲" : "Idle", epoch: 0 },
        wB: { status: zh ? "空闲" : "Idle", epoch: 0 },
        row: { status: "pending", owner: "—", epoch: 0, completions: 0 },
        sql: "SELECT id, status, lease_epoch FROM kboot_jobs WHERE id = 'job_99'; -- epoch=0",
        outcome: "ok",
      },
      {
        title: zh ? "1. Worker A 原子认领任务 → lease_epoch 递增至 1" : "1. Worker A claims job_99 → lease_epoch bumps to 1",
        wA: { status: zh ? "执行中 (持有 epoch=1)" : "Running (epoch=1)", epoch: 1, active: true },
        wB: { status: zh ? "空闲" : "Idle", epoch: 0 },
        row: { status: "running", owner: "Worker A", epoch: 1, completions: 0 },
        sql: "UPDATE kboot_jobs SET status='running', owner='A', lease_epoch=lease_epoch+1 WHERE id='job_99' AND status='pending'; -- 1 row ✓",
        outcome: "ok",
      },
      {
        title: zh ? "2. Worker A 发生长停顿，租约超时！Worker B 合法接管 → epoch = 2" : "2. Worker A stalls past TTL! Worker B reclaims → epoch = 2",
        wA: { status: zh ? "⚡ 停顿中 (陈旧 epoch=1)" : "⚡ Stalled (stale epoch=1)", epoch: 1, warn: true },
        wB: { status: zh ? "执行中 (持有 epoch=2)" : "Running (epoch=2)", epoch: 2, active: true },
        row: { status: "running", owner: "Worker B", epoch: 2, completions: 0 },
        sql: "UPDATE kboot_jobs SET owner='B', lease_epoch=lease_epoch+1 WHERE id='job_99' AND lease_until < now; -- epoch=2 ✓",
        outcome: "warn",
      },
      {
        title: zh ? "3. 僵尸 Worker A 苏醒并提交 ACK(epoch=1) → 围栏拦截 409！" : "3. Zombie Worker A wakes & sends ACK(epoch=1) → 409 Fenced!",
        wA: { status: zh ? "✗ 被围栏拒绝 (409 Stale)" : "✗ Fenced (409 Stale)", epoch: 1, bad: true },
        wB: { status: zh ? "安全执行中 (epoch=2)" : "Running safely (epoch=2)", epoch: 2, active: true },
        row: { status: "running", owner: "Worker B", epoch: 2, completions: 0 },
        sql: "UPDATE kboot_jobs SET status='done' WHERE id='job_99' AND lease_epoch=1; -- 0 rows affected → 409 REJECTED!",
        outcome: "bad",
      },
      {
        title: zh ? "4. Worker B 以最新 epoch=2 提交 ACK → 精确完成一次！" : "4. Worker B commits ACK(epoch=2) → Exact-Once Complete!",
        wA: { status: zh ? "已放弃" : "Aborted", epoch: 1 },
        wB: { status: zh ? "✓ 完成提交 (epoch=2)" : "✓ Committed (epoch=2)", epoch: 2, ok: true },
        row: { status: "done", owner: "Worker B", epoch: 2, completions: 1 },
        sql: "UPDATE kboot_jobs SET status='done' WHERE id='job_99' AND lease_epoch=2; -- 1 row affected → DONE ✓",
        outcome: "ok",
      },
    ];

    var idx = 0;
    var timer = null;
    function stop() { if (timer) { clearInterval(timer); timer = null; } }

    function render() {
      var ev = EVENTS[idx];
      actorsEl.innerHTML =
        '<div class="k-lab-actor' + (ev.wA.active ? " is-active" : "") + (ev.wA.warn ? " is-warn" : "") + (ev.wA.bad ? " is-bad" : "") + '">' +
          '<div class="k-lab-actor-hdr"><strong>Worker A</strong><code>epoch=' + ev.wA.epoch + '</code></div>' +
          '<div class="k-lab-actor-st">' + ev.wA.status + '</div>' +
        '</div>' +
        '<div class="k-lab-actor is-db">' +
          '<div class="k-lab-actor-hdr"><strong>DB · job_99</strong><code>epoch=' + ev.row.epoch + '</code></div>' +
          '<div class="k-lab-actor-st">status=<code>' + ev.row.status + '</code> · owner=<code>' + ev.row.owner + '</code> · done=<code>' + ev.row.completions + '</code></div>' +
        '</div>' +
        '<div class="k-lab-actor' + (ev.wB.active ? " is-active" : "") + (ev.wB.ok ? " is-ok" : "") + '">' +
          '<div class="k-lab-actor-hdr"><strong>Worker B</strong><code>epoch=' + ev.wB.epoch + '</code></div>' +
          '<div class="k-lab-actor-st">' + ev.wB.status + '</div>' +
        '</div>';

      sqlEl.className = "k-lab-lf-sql is-" + ev.outcome;
      sqlEl.innerHTML = '<div class="k-lab-lf-title">' + ev.title + '</div><code>' + ev.sql + '</code>';

      invsEl.innerHTML =
        '<span class="k-lab-inv is-ok">MonotonicEpoch (0→1→2) ✓</span>' +
        '<span class="k-lab-inv is-ok">StaleAckRejected ✓</span>' +
        '<span class="k-lab-inv is-ok">Completions ≤ 1 (' + ev.row.completions + ') ✓</span>';

      statEl.textContent = "Step " + idx + " / " + (EVENTS.length - 1) + " · lease_epoch=" + ev.row.epoch;
    }

    if (btnNext) {
      btnNext.addEventListener("click", function () {
        stop();
        idx = (idx + 1) % EVENTS.length;
        render();
      });
    }
    if (btnReset) {
      btnReset.addEventListener("click", function () { stop(); idx = 0; render(); });
    }
    if (btnReplay) {
      btnReplay.addEventListener("click", function () {
        stop();
        idx = 0;
        render();
        timer = setInterval(function () {
          if (idx + 1 < EVENTS.length) { idx += 1; render(); }
          else stop();
        }, reducedMotion ? 900 : 750);
      });
    }

    idx = 3; // Land directly on the dramatic Zombie A 409 fencing frame!
    render();
  }

  /* =========================================================================
   * 6. K Native 3-Phase Mathematical Proof Gate Simulator (k verify)
   * ========================================================================= */
  function initKVerifyGate(root) {
    var zh = root.getAttribute("data-lang") === "zh";
    var codeEl = root.querySelector("[data-kv-code]");
    var phasesEl = root.querySelector("[data-kv-phases]");
    var logEl = root.querySelector("[data-kv-log]");
    var statEl = root.querySelector("[data-kv-stat]");
    var caseBtns = root.querySelectorAll("[data-kv-case]");
    var btnRun = root.querySelector("[data-kv-run]");
    if (!codeEl || !phasesEl || !logEl || !statEl) return;

    var CASES = {
      valid: {
        code:
          "nowrap fn calc_fee_cents(amount: i64, bps: i64) -> i64\n" +
          "    requires 0 <= amount && amount <= 100000000000\n" +
          "    requires 0 <= bps && bps <= 10000\n" +
          "    ensures fee_ok: 0 <= result && result <= amount\n" +
          "{ return (amount * bps) / 10000; }",
        phases: [
          { name: "Phase 1 · K_WITNESS", status: "pass", detail: zh ? "SAT (amount=100, bps=250) → 前提非空" : "SAT (amount=100, bps=250) → Non-vacuous" },
          { name: "Phase 2 · K_MUTANT", status: "pass", detail: zh ? "SAT (result'=amount+1 违约) → 契约有杀伤力" : "SAT (mutated result' fails) → Non-tautology" },
          { name: "Phase 3 · K_PROOF", status: "pass", detail: zh ? "UNSAT (¬fee_ok ∧ ¬overflow) → 全域成立" : "UNSAT (¬fee_ok ∧ ¬overflow) → Proved ∀ inputs" },
        ],
        verdict: zh ? "✓ SMT-Verified · 签发 SHA-256 --proof-cert" : "✓ SMT-Verified · Issued SHA-256 --proof-cert",
        stat: "SMT-Verified · 0 counterexamples",
      },
      vacuous: {
        code:
          "fn broken_pre(x: i64) -> i64\n" +
          "    requires x > 10 && x < 5   // 矛盾前提！\n" +
          "    ensures impossible: result == 999999\n" +
          "{ return x; }",
        phases: [
          { name: "Phase 1 · K_WITNESS", status: "fail", detail: zh ? "UNSAT (不存在 x > 10 ∧ x < 5) → 拦截 Vacuous！" : "UNSAT (no x > 10 ∧ x < 5) → Vacuous BLOCKED!" },
          { name: "Phase 2 · K_MUTANT", status: "skip", detail: zh ? "Fail-Closed 中止" : "Halted fail-closed" },
          { name: "Phase 3 · K_PROOF", status: "skip", detail: zh ? "拒绝签发证书" : "Certificate refused" },
        ],
        verdict: zh ? "✗ Vacuous (exit 1) · 阻断 false ==> anything 伪证明" : "✗ Vacuous (exit 1) · Blocked false ==> anything",
        stat: "FAIL · Vacuous @ Phase 1",
      },
      weak: {
        code:
          "fn weak_spec(x: i64) -> i64\n" +
          "    requires 0 <= x && x <= 100\n" +
          "    ensures tautology: result == result   // 永真水契约！\n" +
          "{ return x + 1; }",
        phases: [
          { name: "Phase 1 · K_WITNESS", status: "pass", detail: zh ? "SAT (x=0) → 前提可满足" : "SAT (x=0) → Precondition satisfiable" },
          { name: "Phase 2 · K_MUTANT", status: "fail", detail: zh ? "UNSAT (任意篡改 result' 均满足) → 拦截 Weak-Spec！" : "UNSAT (any mutated result' passes) → Weak-Spec BLOCKED!" },
          { name: "Phase 3 · K_PROOF", status: "skip", detail: zh ? "拒绝签发证书" : "Certificate refused" },
        ],
        verdict: zh ? "✗ Weak-Spec (exit 1) · 阻断无法捕捉 Bug 的永真契约" : "✗ Weak-Spec (exit 1) · Blocked tautological spec",
        stat: "FAIL · Weak-Spec @ Phase 2",
      },
      overflow: {
        code:
          "nowrap fn sq_unbounded(x: i64) -> i64\n" +
          "    requires x >= 0   // 漏掉上界导致 x * x 溢出！\n" +
          "    ensures pos: result >= 1\n" +
          "{ return x * x + 1; }",
        phases: [
          { name: "Phase 1 · K_WITNESS", status: "pass", detail: zh ? "SAT (x=0) → 前提可满足" : "SAT (x=0) → Precondition satisfiable" },
          { name: "Phase 2 · K_MUTANT", status: "pass", detail: zh ? "SAT (result'=0 违约) → 契约非永真" : "SAT (result'=0 fails) → Spec has teeth" },
          { name: "Phase 3 · K_PROOF", status: "fail", detail: zh ? "SAT 反例：x = 3037000500 → x*x 溢出 i64.max！" : "SAT Counterexample: x = 3037000500 overflows i64!" },
        ],
        verdict: zh ? "✗ Counterexample (exit 1) · 可用 --emit-repro --replay 实跑复现" : "✗ Counterexample (exit 1) · Reproducible via --emit-repro --replay",
        stat: "FAIL · Counterexample @ Phase 3",
      },
    };

    var cur = "valid";
    var revealed = 3;
    var timer = null;
    function stop() { if (timer) { clearInterval(timer); timer = null; } }

    function render() {
      var c = CASES[cur];
      codeEl.textContent = c.code;
      phasesEl.innerHTML = "";
      c.phases.forEach(function (p, i) {
        var shown = i < revealed;
        var stCls = !shown ? "is-pend" : ("is-" + p.status);
        var card = el("div", "k-lab-kv-card " + stCls);
        var icon = !shown ? "…" : (p.status === "pass" ? "✓" : (p.status === "fail" ? "✗" : "—"));
        card.innerHTML =
          '<div class="k-lab-kv-hdr"><strong>' + p.name + '</strong><span>' + icon + '</span></div>' +
          '<div class="k-lab-kv-det">' + (shown ? p.detail : (zh ? "等待上一阶段..." : "Waiting...")) + '</div>';
        phasesEl.appendChild(card);
      });
      logEl.textContent = revealed >= 3 ? c.verdict : (zh ? "正在运行纯 K 内置定理证明器 (--solver builtin)..." : "Running built-in pure-K prover (--solver builtin)...");
      statEl.textContent = revealed >= 3 ? c.stat : "Proving...";
    }

    function runCase(key) {
      stop();
      cur = key;
      revealed = 0;
      caseBtns.forEach(function (b) {
        b.classList.toggle("is-primary", b.getAttribute("data-kv-case") === key);
      });
      render();
      timer = setInterval(function () {
        revealed += 1;
        render();
        if (revealed >= 3) stop();
      }, reducedMotion ? 450 : 380);
    }

    caseBtns.forEach(function (b) {
      b.addEventListener("click", function () { runCase(b.getAttribute("data-kv-case")); });
    });
    if (btnRun) btnRun.addEventListener("click", function () { runCase(cur); });

    render();
  }

  var INITS = {
    cache_line: initCacheLine,
    prefix8: initPrefix8,
    coroutine_unwind: initCoroutineUnwind,
    lut_validate: initLutValidate,
    tla_lease_fence: initTlaLeaseFence,
    k_verify_gate: initKVerifyGate,
  };

  function boot() {
    document.querySelectorAll("[data-kb-lab]").forEach(function (node) {
      var kind = node.getAttribute("data-kb-lab");
      if (INITS[kind]) INITS[kind](node);
    });
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", boot);
  } else {
    boot();
  }
})();
