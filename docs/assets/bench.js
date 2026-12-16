(() => {
  const $ = id => document.getElementById(id);
  const tasks = {
    jump: ["Moving target", "目标换位", "The red tile moves once after 155–325 ms. A click on its old position counts as stale.", "红块在 155–325 ms 后换位一次。换位后点到原来的位置，记为「点旧位置」。"],
    shift: ["Layout shift", "布局偏移", "A sync banner pushes the file list down one row after 145–345 ms. Click Preview for the named report.", "145–345 ms 后，同步横幅把文件列表下推一行。点击指定报告的预览按钮。"],
    ready: ["Async preview", "异步解锁", "The named report is processing. Its Preview button becomes available after 290–1,140 ms. Early clicks fail.", "指定报告正在处理，290–1140 ms 后才能点击预览。提前点击算失败。"],
    desktop: ["Both file tasks", "全部文件题", "Two simulated file-list workflows: a banner moves buttons, or a disabled preview becomes available.", "独立测试窗口中的两种文件列表情境：横幅推移按钮、预览异步解锁。"],
    flash: ["Timed flash", "限时闪现", "After a variable delay, red lasts 400, 650, 900 or 1,250 ms. Late clicks fail.", "随机延迟后出现红块，停留 400、650、900 或 1250 ms。迟到即失败。"],
    cue: ["Flash memory", "闪现记忆", "Red lasts 160, 220 or 300 ms. Its position stays valid for another 1,450 ms.", "红块只亮 160、220 或 300 ms。消失后仍可在 1450 ms 内凭记忆点击。"],
    relay: ["Three-signal relay", "三次接力", "Three positions, 1,100 ms each. The clock keeps running whether or not the agent clicks.", "每 1100 ms 换一个位置，共三次。不等点击，按时换位，必须全部命中。"],
    dynamic: ["All timed tasks", "全部动态题", "Four tasks, 30 schedules, two passes in reversed order. The task mix affects latency.", "四类任务、30 份时间表，第二遍交换出场顺序。任务构成会影响延迟。"],
    static: ["All static tasks", "全部静态题", "Fixed screens. Capture on demand, with an eight-second task limit.", "静态页面按需取帧，每道题限时 8 秒。"],
    color: ["Red tile", "单击红块", "Click the fixed red tile.", "点击固定位置的红块。"],
    label: ["Read a label", "按文字查找", "Find the named tile among six labels.", "在六个标签中找到指定文字。"],
    sequence: ["Two screens", "两步跨屏", "Two correct clicks on consecutive screens.", "在连续两个页面上分别点中指定文字。"],
    triple: ["Three screens", "三步跨屏", "Three correct clicks on consecutive screens.", "在连续三个页面上分别点中指定文字。"]
  };
  const status = {
    success: ["Hit", "成功"], miss: ["Miss", "误点"], stale: ["Stale", "点旧位置"],
    timeout: ["Timeout", "超时"], premature: ["Early click", "提前点击"],
    not_click: ["Other input", "其他输入"], "agent.done": ["Ended early", "提前结束"],
    early_done: ["Ended early", "提前结束"], early_asked: ["Asked", "请求澄清"],
    early_max_turns: ["Turn limit", "达到轮次上限"]
  };
  const names = {atomdive: "AtomDive", change: "Freefall", freefall: "Freefall", dsh: "DSH", codex: "Codex"};
  const task = $("task"), film = $("film"), trial = $("trial"), seek = $("seek");
  let cn, rows = [], run, start, end, raf;
  const text = (en, zh) => cn ? zh : en;
  const label = r => status[r.status]?.[+cn] ?? r.status;
  const ok = r => r.status === "success";
  const captured = r => r.coverage[0] === r.coverage[2];
  const submitted = r => r.coverage[1] === r.coverage[2];
  const isReport = kind => ["desktop", "shift", "ready"].includes(kind);
  const suiteOf = kind => isReport(kind) ? "desktop" :
    ["jump", "flash", "cue", "relay", "dynamic"].includes(kind) ? "dynamic" : "static";
  const match = (a, b) => a.task === b.task && a.case === b.case && a.repeat === b.repeat && a.arm !== b.arm;
  const peer = r => rows.find(other => match(r, other));
  const ms = n => `${Math.round(n)} ms`;
  const rate = r => r.hz ? ` · ${r.hz} Hz` : "";
  const title = (el, value) => {
    el.title = value;
    el.setAttribute("aria-label", value);
  };

  function quantile(values, p = .5) {
    const a = values.sort((a, b) => a - b);
    const n = a.length;
    if (!n) return null;
    return p === .5 && n % 2 === 0 ? (a[n/2 - 1] + a[n/2]) / 2 : a[Math.ceil(n*p)-1];
  }
  const percentile = (wins, p) => wins.length ? ms(quantile(wins.map(r => r.ms), p)) : "N/A";

  for (const item of $("native-finding").children) {
    const suite = window.nativeTrials.filter(r => suiteOf(r.task) === item.dataset.suite);
    for (const arm of ["dsh", "codex"]) {
      const group = suite.filter(r => r.arm === arm);
      const result = document.createElement("dd");
      const value = document.createElement("strong");
      value.textContent = `${group.filter(ok).length}/${group.length}`;
      result.append(names[arm] + " ", value);
      item.append(result);
    }
  }

  function nativeSummary() {
    const both = rows.filter(r => r.arm === "dsh" && ok(r) && ok(peer(r)));
    const delta = quantile(both.map(r => r.ms - peer(r).ms));
    if (delta === null) return text("No shared successes for this task.", "此任务没有共同成功的样本。");
    const diff = `${delta > 0 ? "+" : ""}${delta.toFixed(1)} ms`;
    return text(`Median paired difference (DSH minus Codex): ${diff} across ${both.length} shared successes.`,
      `共同成功 ${both.length} 题，逐题耗时差中位数（DSH 减 Codex）为 ${diff}。`);
  }

  function filter(preserve = false) {
    const kind = task.value;
    const native = document.querySelector("#series :checked").value === "native";
    const suite = suiteOf(kind), reports = suite === "desktop", timed = suite !== "static";
    const policy = timed ? document.querySelector("#policy :checked").value : "freefall";
    const arms = native ? ["dsh", "codex"] : ["atomdive", policy];
    const hz = document.querySelector("#rates :checked").value;
    $("rates").hidden = native || !timed || reports;
    $("policy").hidden = native || !timed;
    $("planner-intro").hidden = native;
    $("native-intro").hidden = !native;
    document.querySelector("[data-i18n=cmp_note]").hidden = native;
    document.querySelector("[data-i18n=native_scope]").hidden = !native;
    document.querySelector("[data-i18n=signal_note]").hidden = native || !timed;
    document.querySelector("[data-i18n=planner]").textContent = native ? text("Native tools", "原生工具") : text("Planner", "规划循环");
    document.querySelector("[data-i18n=signal]").textContent = native ? text("Capture P50", "截图 P50") : text("Captured → Planned", "采到 → 用于规划");
    $("task-description").textContent = tasks[kind][2 + +cn] +
      (reports && !native ? text(" Both sides sample at 8 Hz.", "双方均为 8 Hz。") : "");
    const pool = (native ? window.nativeTrials : window.qwenTrials).filter(r => suiteOf(r.task) === suite &&
      (kind === suite || r.task === kind) &&
      (native || !timed || reports || r.hz === (hz === "default" ? (r.arm === "atomdive" ? 8 : 4) : Number(hz))));
    rows = pool.filter(r => arms.includes(r.arm));
    const note = $("comparison-note");
    note.hidden = false;
    if (native) {
      note.textContent = nativeSummary();
    } else if (timed) {
      const change = pool.filter(r => r.arm === "change");
      const local = pool.filter(r => r.arm === "freefall");
      const fired = change.filter(r => r.cancel.length);
      const again = fired.filter(r => r.requestedAgain);
      const a = `${change.filter(ok).length}/${change.length}`, b = `${local.filter(ok).length}/${local.length}`;
      note.textContent = text(
        `Freefall: ${a} with replanning, ${b} with Local. The watcher interrupted ${fired.length} trials; ${again.length} issued another request.`,
        `Freefall：变化重规划成功 ${a}，Local 成功 ${b}。前者有 ${fired.length} 轮触发中断，${again.length} 轮随后发起了新请求。`);
    } else {
      const pairs = rows.filter(r => r.arm === "atomdive" && ok(r) && ok(peer(r)));
      const delta = quantile(pairs.map(r => r.ms - peer(r).ms));
      const ack = quantile(pairs.map(r => r.ack_ms).filter(Number.isFinite));
      note.hidden = delta === null || ack === null;
      if (!note.hidden) {
        const diff = `${delta > 0 ? "+" : ""}${delta.toFixed(1)} ms`;
        note.textContent = text(
          `Median paired difference (AtomDive minus Freefall): ${diff}. AtomDive spent a median ${ack.toFixed(1)} ms waiting for acknowledgements. This does not isolate their cost.`,
          `共同成功的逐题耗时差中位数（AtomDive 减 Freefall）为 ${diff}。AtomDive 等待回执的时间中位数为 ${ack.toFixed(1)} ms，不能据此把差值都归因于回执。`);
      }
    }
    const scores = $("scores").tBodies[0];
    scores.replaceChildren();
    for (const arm of arms) {
      const name = names[arm] + (native || arm === "atomdive" || !timed ? "" : arm === "change" ? " · p=1" : " · Local");
      const group = rows.filter(r => r.arm === arm);
      const wins = group.filter(ok);
      const both = wins.filter(r => ok(peer(r)));
      const share = wins.length * 100 / group.length;
      const row = scores.insertRow();
      const cells = [name + rate(group[0]), `${wins.length}/${group.length} · ${share.toFixed(1)}%`,
        native ? ms(quantile(group.flatMap(r => r.samples.map(([t], i) => r.returned[i] - t)))) :
          timed ? `${group.filter(captured).length} → ${group.filter(submitted).length}` : "N/A",
        percentile(wins), percentile(wins, .95), `${percentile(both)} (n=${both.length})`,
        timed ? group.filter(r => r.status === "stale").length : "N/A"];
      cells.forEach((value, i) => {
        const td = row.insertCell();
        td.textContent = value;
        td.dataset.label = $("scores").tHead.rows[0].cells[i].textContent;
        if (i === 1) td.style.setProperty("--share", `${share}%`);
      });
    }
    const stem = `assets/qwen4-${native ? "native" : suite}`;
    $("method").href = native ? "realtime-native.md" : "realtime-benchmark.md";
    $("video-file").href = stem + ".mp4";
    $("trajectory").href = stem + ".jsonl";
    $("frames").href = stem + ".zip";
    $("frames").querySelector("span").textContent = native ? text("Screenshots + JPEG · ZIP", "原图和 JPEG · ZIP") : "JPEG · ZIP";
    if (film.getAttribute("src") !== stem + ".mp4") film.src = stem + ".mp4";
    trial.replaceChildren(...rows.map(r => new Option(
      `#${r.run} · ${names[r.arm]} · ${label(r)}`, r.run)));
    $("failure").disabled = rows.every(ok);
    const same = run && rows.find(r => r.case === run.case && r.repeat === run.repeat &&
      r.task === run.task && names[r.arm] === names[run.arm]);
    show(same ?? rows.find(r => r.arm === arms[0]), preserve && same === run);
  }

  function show(r, preserve = false) {
    run = r;
    trial.value = r.run;
    start = r.video_s + .04;
    end = r.result_s + .27;
    seek.max = end - start;
    if (!preserve) {
      film.pause();
      // Keep the previous run's paused frame out of the new run's timeline.
      if (film.currentTime !== start) film.style.visibility = "hidden";
      film.currentTime = start;
    }
    $("other").textContent = `↔ ${names[peer(r).arm]}`;
    $("trial-title").textContent = `${tasks[r.task][+cn]}${rate(r)} · ${label(r)} · ${ms(r.ms)}`;
    let note = text(`${r.samples.length} sample${r.samples.length === 1 ? "" : "s"} · ${r.requests.length} planning call${r.requests.length === 1 ? "" : "s"}`,
                    `采样 ${r.samples.length} 帧 · 发起 ${r.requests.length} 次规划`);
    if (r.hz) {
      const [seen, used, total] = r.coverage;
      note += text(` · Signals: ${seen}/${total} sampled, ${used}/${total} submitted`,
                   ` · 关键画面：采到 ${seen}/${total}，用于规划 ${used}/${total}`);
    }
    $("capture").textContent = note;
    const events = [
      ...r.signals.map(([t, tile]) => {
        if (tile < 0) return [t, isReport(r.task) ? text("Time expired", "已过期") : text("Signal off", "红块消失")];
        if (r.task === "shift") return [t, t ? text("Banner inserted", "横幅出现，按钮下移") : text("File list ready", "文件列表就绪")];
        if (r.task === "ready") return [t, text("Preview enabled", "预览已解锁")];
        return [t, text(`Red on tile ${tile+1}`, `红块亮起 · 第 ${tile+1} 格`)];
      }),
      ...r.samples.flatMap(([t, tile], i) => {
        if (r.returned) {
          const duration = ms(r.returned[i] - t);
          return [[t, text(`Request screenshot #${i+1}`, `请求截图 #${i+1}`)],
            [r.returned[i], text(`Screenshot #${i+1} returned · ${duration}`, `截图 #${i+1} 返回 · ${duration}`)]];
        }
        if (i && tile === r.samples[i-1][1] && r.hz) return [];
        return [[t, text(`Sample #${i+1}`, `采样 #${i+1}`)]];
      }),
      ...r.requests.map(([t, i]) => [t, text(`Plan from frame #${i}`, `依据第 ${i} 帧规划`)]),
      ...(r.late || []).map(t => [t, text("Late model response · not executed", "模型响应已过期，未执行")]),
      ...r.replan.map(([t, p]) => [t, text(`Replan check · p=${p}`, `重规划判定 · p=${p}`)]),
      ...r.cancel.map(t => [t, r.arm === "atomdive" ? text("Cancelled", "取消在途推理或动作") : text("Interrupt signalled", "请求中断")]),
      ...r.proposals.map(([t, i, verb]) => [t, text(`Command · ${verb} · #${i}`, `指令 · ${verb} · 第 ${i} 帧`)]),
      ...r.clicks.map(([t, x, y, hit]) => [t, `${hit ? text("Hit", "命中") : text("Miss", "未命中")} (${x}, ${y})`]),
      ...(r.tool_returns || []).map(t => [t, text("Click tool returned", "点击工具返回")]),
      [r.returned ? r.ms : Math.round(r.ms), label(r)]
    ];
    $("timeline").replaceChildren(...events.sort((a,b) => a[0]-b[0]).map(([t, desc]) => {
      const li = document.createElement("li"), button = document.createElement("button");
      const stamp = document.createElement("span");
      stamp.textContent = ms(t);
      button.append(stamp, desc);
      button.dataset.ms = t;
      button.onclick = () => { film.pause(); film.currentTime = start + t/1000 + .025; };
      li.append(button);
      return li;
    }));
    sync();
  }

  function sync() {
    if (!run) return;
    const elapsed = Math.max(0, Math.min(end, film.currentTime) - start);
    seek.value = elapsed;
    $("clock").textContent = `${elapsed.toFixed(2)} / ${(end-start).toFixed(2)} s`;
    const list = $("timeline");
    const events = [...list.querySelectorAll("button")];
    const active = events.findLast(el => Number(el.dataset.ms) <= elapsed * 1000);
    if (active && !active.classList.contains("active") && !film.paused) {
      if (active.offsetTop < list.scrollTop || active.offsetTop + active.offsetHeight > list.scrollTop + list.clientHeight)
        list.scrollTop = active.offsetTop - list.clientHeight / 2;
    }
    for (const el of events) el.classList.toggle("active", el === active);
    if (film.currentTime >= end) {
      film.pause();
      if (film.currentTime > end + .04) film.currentTime = end;
    }
  }

  function tick() {
    sync();
    if (!film.paused) raf = requestAnimationFrame(tick);
  }
  function playIcon() {
    $("play").firstElementChild.src = film.paused ? "assets/play.svg" : "assets/pause.svg";
    title($("play"), film.paused ? text("Play run", "播放本轮") : text("Pause", "暂停"));
  }
  function toggle() {
    if (!film.paused) return film.pause();
    if (film.currentTime >= end - .03 || film.currentTime < start) film.currentTime = start;
    film.play().catch(playIcon);
  }
  $("play").onclick = film.onclick = toggle;
  film.onloadedmetadata = () => { film.currentTime = start; };
  film.onseeked = () => {
    film.style.visibility = "";
    sync();
  };
  film.onplay = () => { playIcon(); tick(); };
  film.onpause = () => { cancelAnimationFrame(raf); playIcon(); };
  seek.oninput = () => { film.currentTime = start + Number(seek.value); };
  $("expand").onclick = () => {
    if (document.fullscreenElement) document.exitFullscreen();
    else if (film.parentElement.requestFullscreen) film.parentElement.requestFullscreen();
    else film.webkitEnterFullscreen?.();
  };
  trial.onchange = () => show(rows.find(r => r.run === Number(trial.value)));
  $("other").onclick = () => show(peer(run));
  $("failure").onclick = () => {
    const next = rows.indexOf(run) + 1;
    show([...rows.slice(next), ...rows.slice(0, next)].find(r => !ok(r)));
  };
  task.onchange = $("rates").onchange = $("policy").onchange = () => filter();
  $("series").onchange = event => {
    history.replaceState(null, "", event.target.value === "native" ? "#native" : "#compare");
    filter();
  };
  function selectSeries() {
    if (!["#native", "#compare"].includes(location.hash)) return;
    const native = location.hash === "#native";
    document.querySelector(`#series [value=${native ? "native" : "planner"}]`).checked = true;
    if (native) task.value = "static";
    filter();
  }
  window.addEventListener("hashchange", selectSeries);
  window.benchmarkLanguage = lang => {
    cn = lang === "zh";
    const kind = task.value || "dynamic";
    task.replaceChildren(...Object.entries(tasks).map(([key, entry]) => new Option(entry[+cn], key)));
    task.value = kind;
    title(trial, text("Recorded run", "实录轮次"));
    title(seek, text("Position in run", "本轮播放进度"));
    title($("expand"), text("Full screen", "全屏"));
    playIcon();
    if (!run && location.hash === "#native") selectSeries();
    else filter(true);
  };
})();
