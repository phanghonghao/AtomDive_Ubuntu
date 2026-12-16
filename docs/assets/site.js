const steps = Array.from(document.querySelectorAll(".steps button"));
const panel = document.getElementById("panel");
const caption = document.getElementById("caption");
const feedback = document.getElementById("feedback");
const prev = document.getElementById("prev");
const next = document.getElementById("next");
const langBtn = document.getElementById("lang-toggle");
const themeBtn = document.getElementById("theme-toggle");
const movie = document.getElementById("live-video");
const playMovie = document.getElementById("live-play");
const sound = document.getElementById("live-sound");
const seekMovie = document.getElementById("live-seek");
const restart = document.getElementById("live-restart");
const expand = document.getElementById("live-expand");
const moments = [...document.querySelectorAll(".moments button")];
// Fixture execution times in the two JSONL traces, plus the first pause in the audio.
const momentMs = {
  en: [1463, 2513, 6891, 12306, 19317],
  zh: [1963, 3416, 7215, 12651, 20261]
};
const localized = [...document.querySelectorAll("[data-i18n]")];
const zh = Object.fromEntries(localized.map(el => [el.dataset.i18n, el.innerHTML]));
const en = {
  nav_compare: "Benchmark",
  nav_evidence: "Engine",
  nav_live: "Live",
  nav_setup: "Setup",
  hero_eyebrow: "MIT licensed · Built on Basalt",
  hero_sub: "A self-hosted, real-time Mac agent.<br><strong>Your draft opens mid-sentence.</strong>",
  hero_download: "Download",
  hero_github: "View source",
  hero_caption: "1× · Synthetic voice, local transcription, test inbox. No mail sent.",
  moment_inbox: "Inbox",
  moment_draft: "Draft",
  moment_pause: "1st pause",
  moment_friday: "Friday",
  moment_monday: "→ Monday",
  cmp_title: "Matched Qwen4 Benchmarks",
  series: "Comparison",
  cmp_intro: "One model, the same timed tasks. The clock runs from the text goal to the last correct click in a test window. These planner runs exclude speech, human approval and OS input.",
  finding: "At 8 Hz, AtomDive finished 44/60 timed tasks. Replanning raised Freefall from 3/60 to 14/60. On static tasks AtomDive finished 95/96 and Freefall 89/96, with Freefall faster on 73 of 88 shared successes.",
  task: "Task",
  policy: "Freefall replan policy",
  on_change: "Replan on change",
  rate: "Sampling rate",
  rate_default: "8 vs 4 Hz",
  planner: "Planner",
  wins: "Success",
  signal: "Captured → Planned",
  signal_note: "Trials that captured the required changes → trials that submitted them for planning, including cancelled requests. Only new positions count after a move. Relays require all three signals.",
  median: "Success P50",
  p95: "Success P95",
  paired: "Paired P50",
  stale: "Stale clicks",
  cmp_note: "Freefall keeps its own watcher and waits. When the watcher asks, the experimental policy returns 1.0 instead of Local’s 0.1 (threshold 0.6). Neither is the full voice product. Standard capture is 4 Hz; the 1 Hz Qwen Live cap belongs to a separate voice path.",
  native_intro: "The same Qwen4 planner uses DSH or Codex to capture the screen and click. Timing runs from the text goal to the last correct mouse-up in the test window, including OS input but excluding setup, authorization and speech. Results show successful trials / total trials.",
  native_static: "Static targets and page changes",
  native_dynamic: "Flashes, moving targets and relays",
  native_desktop: "File previews that move or unlock",
  native_scope: "Both tools capture on demand, one step at a time. Capture latency includes the tool response. These are not the products’ own planners or fixed-rate trials. Compare within this pair, not across the two experiments.",
  next_fail: "Next failure",
  method: "Methods & reproduction",
  pillars_kicker: "How it works",
  pillars_title: "Screen, speech and shared control",
  p1_title: "React to a changing screen",
  p1_desc: "Capture runs at up to 8 fps. New frames can interrupt a stale decode while the model is working. That does not mean eight actions per second.",
  p2_title: "Keep audio on your Mac",
  p2_desc: "Apple Speech transcribes locally. Your server sees transcripts, shared pixels and tool results, which can contain sensitive data. Muting does not stop screen sharing.",
  p3_title: "Take back control",
  p3_desc: "Clicks, drags, scrolling and keystrokes cancel pending work. Moving the pointer alone does not. Press Esc twice within a second to pause. Completed actions cannot be undone automatically.",
  engine_title: "Async Real-Time Loop",
  engine_intro: "AtomDive changes how the Basalt server schedules work. Capture, vision encoding and inference run independently in one session, so a new frame can interrupt decoding. Model weights and CUDA kernels stay the same.",
  serial_title: "Serial screenshot CUA",
  serial_note: "Illustration · The next capture waits for the click",
  serial_shot: "Capture",
  serial_plan: "Plan",
  serial_click: "Click",
  serial_next: "Recapture",
  run_title: "The button moves while the model is thinking",
  run_note: "AtomDive Realtime · Synthetic target · Frames 8–14 · Not to scale",
  lane_video: "Frame stream",
  frame_shift: "1,110 ms · F11 accepted",
  lane_vision: "Vision encoder",
  skip_duplicate: "Skip duplicates",
  lane_model: "Inference",
  cancel_decode: "F8 · Decode cancelled",
  resume_decode: "F11 · Replan",
  lane_action: "Execution",
  no_click: "No click issued for F8",
  click_ack: "F11 · Click ACK",
  kv_title: "Frame 11 · 1,476 input tokens",
  kv_cached: "1,227 reused from KV cache",
  kv_fresh: "249 new",
  run_explain: "Just after the first output from frame 8, frame 11 showed the new position. The server stopped the old decode and issued a click for the new target. Basalt reused the cached prefix shared by both inputs.",
  ev_caption: "Qwen4-35B-A3B · 8 fps synthetic target · Circles added after inference",
  ev_title: "Four frames from the same run",
  ev1_t: "F1 · Revoke a pending click",
  ev1_d: "The target moves after the server issues a click. The server sends action.cancelled for that action ID and ignores the late acknowledgement.",
  ev2_t: "F5 · Reuse the KV prefix",
  ev2_d: "The next request reuses 624 input tokens. The replacement click hits the new position.",
  ev3_t: "F8 · Interrupt decoding",
  ev3_d: "The target moves again just after the first output. This time the server stops decoding before issuing a click.",
  ev4_t: "F11 · Verify the click",
  ev4_d: "The command coordinates (767, 250) map to pixel (392, 80), the center of the target.",
  live_kicker: "Mac client · Live input and approvals",
  live_title: "Act mid-sentence, confirm what matters",
  live_example: "Say “Draft an email to my professor” and AtomDive opens a blank draft without guessing the recipient. You choose the address and confirm before sending.",
  live_note: "Live asks before each input by default. Source builds can skip prompts for some navigation and edits until you pause. Sending and deleting always require approval.",
  s1_t: "Open Mail",
  s2_t: "Draft an email to my professor",
  s3_t: "Prof. Lee, next week’s office hours",
  practice_kicker: "Mac client recording · 6.3 seconds",
  practice_title: "Try the red button first",
  practice_body: "Pick Red Button Demo in the menu bar. Targets and clicks are simulated, inference runs on your GPU. No Screen Recording, microphone or Accessibility permissions required. The four-frame trace above is a separate run.",
  dl_title: "Download AtomDive",
  dl_notes: "Release notes",
  dl_notice: "Both downloads are v0.8.0-rt.1. Verify the SHA256 checksums. The Mac build is ad hoc signed and not notarized. LAN pairing and fewer Live prompts require current source builds.",
  dl_mac_t: "macOS client",
  dl_mac_d: "Apple silicon · ZIP requires macOS 26+",
  dl_mac_source: "Build for macOS 14 or 15",
  dl_zip: "Download ZIP",
  dl_srv_t: "Linux server",
  dl_srv_d: "x64 · NVIDIA Blackwell · CUDA 13 · Vision model not included",
  dl_tar: "Download TAR.GZ",
  setup_kicker: "Quick start",
  setup_title: "Connect your GPU",
  doc_srv: "Server protocol & docs",
  doc_live: "Live & permissions",
  st1_t: "1. Start the Linux server",
  st1_d: "Verify and unpack the archive. Install uv and CUDA 13 with cuBLAS. Replace MODEL.basalt with a vision-capable model that includes a projector.",
  st2_t: "2. Choose a connection",
  local_t: "Local port · works with the downloads",
  local_d: "Use an existing local port or replace user@gpu-host with your GPU host and keep this SSH tunnel open on your Mac.",
  pair_t: "Direct pairing · source builds, no SSH",
  pair_d: "Build both ends from source. In a second terminal on the GPU host, substitute its LAN or VPN IP. Restrict port 8443 to trusted peers. Paste the entire ad1 line into the Mac pairing settings. It is a reusable secret.",
  st3_t: "3. Try the Red Button Demo",
  st3_d1: "Open the client and select the demo from the menu bar. It tests inference, KV reuse and cancellation without touching your desktop.",
  st3_d2: "For Live, select the waveform and confirm screen and microphone sharing. Muting does not stop screen sharing.",
  faq_title: "Limits & FAQ",
  q1: "Why can fast-moving screens slow the agent down?",
  a1: "Sampling more often can catch changes earlier, but each change can interrupt a decode. Capture, inference and input run on different clocks. A brief signal can be captured and still disappear before the click.",
  q2: "Does Live transcription require macOS 26?",
  a2: "No. Live needs on-device Apple Speech support for your language and never falls back to cloud transcription. On Apple silicon, source builds target macOS 14 and later. They use system blur on macOS 14 and 15 and native Liquid Glass on macOS 26 and later. The published v0.8.0-rt.1 ZIP still requires macOS 26+.",
  q_gpu: "Why does the server need NVIDIA Blackwell?",
  a_gpu: "The server runs the vision model using Basalt’s Blackwell inference kernels. The Mac captures the screen, transcribes speech and carries out actions without an NVIDIA GPU.",
  q3: "How does AtomDive relate to Basalt?",
  a3: "AtomDive extends Basalt v0.8.0 with a real-time video and action protocol, shared control and a native Swift and Metal client. The project is MIT licensed."
};

let current = 0;
let lang;

function label(element, title) {
  element.title = title;
  element.setAttribute("aria-label", title);
}

function applyTheme(nextTheme, persist = false) {
  const dark = nextTheme === "dark";
  document.documentElement.dataset.theme = dark ? "dark" : "light";
  if (themeBtn) {
    themeBtn.textContent = dark ? "☀" : "☾";
    const cn = lang === "zh";
    label(themeBtn, dark ? (cn ? "切换浅色" : "Switch to light mode") : (cn ? "切换深色" : "Switch to dark mode"));
  }
  if (persist) {
    try { localStorage.setItem("atomdive-theme", dark ? "dark" : "light"); } catch {}
  }
}

function applyLang(nextLang) {
  lang = nextLang;
  const cn = lang === "zh";
  document.documentElement.lang = cn ? "zh-CN" : "en";
  document.title = cn ? "AtomDive · 自托管实时 Mac 桌面代理" : "AtomDive · Self-hosted real-time Mac agent";
  langBtn.textContent = cn ? "EN" : "中文";
  langBtn.setAttribute("aria-label", cn ? "Switch to English" : "切换至中文");
  document.querySelector("nav").setAttribute("aria-label", cn ? "主导航" : "Navigation");
  const traceImg = document.querySelector(".trace-frame img");
  if (traceImg) {
    traceImg.alt = cn
      ? "AtomDive 四帧轨迹：动作撤销、KV 复用、解码打断与最终落点"
      : "Four AtomDive frames: action cancellation, KV reuse, interrupted decoding and the final hit";
  }
  document.querySelector(".steps").setAttribute("aria-label", cn ? "语音片段" : "Speech segments");
  prev.title = cn ? "上一步" : "Previous";
  prev.setAttribute("aria-label", prev.title);
  localized.forEach(el => {
    const val = (cn ? zh : en)[el.dataset.i18n];
    if (val !== undefined) el.innerHTML = val;
  });
  document.querySelectorAll(".command button").forEach(button => {
    button.title = cn ? "复制命令" : "Copy command";
    button.setAttribute("aria-label", button.title);
  });
  select(current);
  localizeMovie(cn);
  applyTheme(document.documentElement.dataset.theme || "light");
  if (typeof window.benchmarkLanguage === "function") window.benchmarkLanguage(lang);
}

function localizeMovie(cn) {
  const stem = `assets/live-mail-${lang}`;
  document.getElementById("live-movie").href = stem + ".mp4";
  document.getElementById("live-trace").href = stem + ".jsonl";
  movie.lang = document.documentElement.lang;
  movie.setAttribute("aria-label", cn ? "Live 邮件草稿实录" : "Live email draft recording");
  document.querySelector(".moments").setAttribute("aria-label", cn ? "实录关键帧" : "Recording highlights");
  label(seekMovie, cn ? "播放进度" : "Playback position");
  label(restart, cn ? "重新播放" : "Replay from start");
  label(expand, cn ? "全屏" : "Full screen");
  moments.forEach((button, i) => {
    const time = button.querySelector("time");
    const ms = momentMs[lang][i];
    time.dateTime = `PT${ms / 1000}S`;
    time.textContent = `${(Math.round(ms / 10) / 100).toFixed(2)} s`;
  });
  if (movie.getAttribute("src") !== stem + ".mp4") {
    const playing = !movie.paused;
    movie.poster = stem + ".png";
    movie.src = stem + ".mp4";
    if (playing) startMovie();
  }
  movieControls();
  showMoment();
}

function movieControls() {
  const cn = lang === "zh";
  label(playMovie, movie.paused ? (cn ? "播放实录" : "Play recording") : (cn ? "暂停" : "Pause"));
  label(sound, movie.muted ? (cn ? "开启声音" : "Unmute") : (cn ? "静音" : "Mute"));
  playMovie.firstElementChild.src = movie.paused ? "assets/play.svg" : "assets/pause.svg";
  sound.firstElementChild.src = movie.muted ? "assets/volume-x.svg" : "assets/volume-2.svg";
  movie.loop = movie.muted && !matchMedia("(prefers-reduced-motion: reduce)").matches;
}

function showMoment() {
  seekMovie.value = movie.currentTime;
  const active = momentMs[lang].findLastIndex(ms => ms <= movie.currentTime * 1000);
  moments.forEach((button, i) => button.setAttribute("aria-current", i === active ? "time" : "false"));
}

function startMovie() {
  movie.play().catch(movieControls);
}

movie.onplay = movie.onpause = movie.onvolumechange = movieControls;
movie.onloadedmetadata = () => { seekMovie.max = movie.duration; };
movie.ontimeupdate = movie.onseeked = showMoment;
movie.onclick = playMovie.onclick = () => {
  if (!movie.controls) movie.paused ? startMovie() : movie.pause();
};
sound.onclick = () => { movie.muted = !movie.muted; };
restart.onclick = () => { movie.currentTime = 0; startMovie(); };
seekMovie.oninput = () => { movie.currentTime = seekMovie.valueAsNumber; };
moments.forEach((button, i) => {
  button.onclick = () => {
    movie.pause();
    // The window paints just after the action. Stop on the resulting frame.
    movie.currentTime = momentMs[lang][i] / 1000 + .12;
  };
});
expand.onclick = () => movie.requestFullscreen ? movie.requestFullscreen() : movie.webkitEnterFullscreen?.();
movie.onfullscreenchange = () => { movie.controls = document.fullscreenElement === movie; };

function select(index) {
  current = index;
  steps.forEach((button, i) => button.setAttribute("aria-pressed", String(index === i)));
  prev.disabled = index === 0;
  const replay = index === steps.length - 1;
  next.title = replay ? (lang === "zh" ? "重新演示" : "Replay") : (lang === "zh" ? "下一步" : "Next");
  next.setAttribute("aria-label", next.title);
  next.querySelector("img").src = replay ? "assets/rotate-ccw.svg" : "assets/arrow-right.svg";
  panel.src = `assets/live-${index}.png`;
  panel.alt = `Live: ${steps[index].querySelector("strong").textContent}`;
  const cap = lang === "zh" ? steps[index].dataset.captionZh : steps[index].dataset.captionEn;
  caption.textContent = cap;
  feedback.textContent = cap;
}

steps.forEach((button, i) => button.addEventListener("click", () => select(i)));
prev.addEventListener("click", () => select(current - 1));
next.addEventListener("click", () => select((current + 1) % steps.length));
langBtn.addEventListener("click", () => applyLang(lang === "zh" ? "en" : "zh"));

const savedTheme = (() => { try { return localStorage.getItem("atomdive-theme"); } catch { return null; } })();
const mediaDark = matchMedia("(prefers-color-scheme: dark)");
applyTheme(savedTheme || (mediaDark.matches ? "dark" : "light"));
mediaDark.addEventListener?.("change", e => {
  try { if (!localStorage.getItem("atomdive-theme")) applyTheme(e.matches ? "dark" : "light"); } catch {}
});
themeBtn?.addEventListener("click", () => {
  applyTheme(document.documentElement.dataset.theme === "dark" ? "light" : "dark", true);
});

document.querySelectorAll(".command button").forEach(button => {
  const icon = button.querySelector("img");
  let timer;
  button.addEventListener("click", async () => {
    const code = button.parentElement.querySelector("code");
    try {
      await navigator.clipboard.writeText(code.textContent);
      icon.src = "assets/check.svg";
      button.title = lang === "zh" ? "已复制" : "Copied";
    } catch {
      window.getSelection().selectAllChildren(code);
      button.title = lang === "zh" ? "命令已选中" : "Selected";
    }
    feedback.textContent = button.title;
    clearTimeout(timer);
    timer = setTimeout(() => {
      icon.src = "assets/copy.svg";
      button.title = button.getAttribute("aria-label");
    }, 1800);
  });
});

applyLang("en");
if (!matchMedia("(prefers-reduced-motion: reduce)").matches) startMovie();
