// Hero demo: a scripted walkthrough of ClassRecorder on a 1600x1000 virtual desktop.
// Everything runs on a pausable clock, so Pause, chapter jumps and offscreen pausing just work.
(() => {
  const $ = (s, r = document) => r.querySelector(s);
  const stage = $("#dStage"); if (!stage) return;
  const viewport = $("#dViewport"), world = $("#dWorld"), cursor = $("#dCursor");
  const W = 1600, H = 1000;
  const reduced = matchMedia("(prefers-reduced-motion: reduce)").matches;

  const fit = () => { viewport.style.transform = `scale(${stage.clientWidth / W})`; };
  new ResizeObserver(fit).observe(stage); fit();

  // ---------- pausable clock ----------
  let clock = 0, last = null, playing = !reduced, visible = true, gen = 0;
  const jobs = new Set(), STOP = Symbol("stop");
  const live = () => playing && visible;
  const sleep = ms => { const my = gen, t = clock + ms; return new Promise((res, rej) => jobs.add({ my, rej, step: () => clock >= t && (res(), true) })); };
  const ease = p => p < .5 ? 4 * p * p * p : 1 - Math.pow(-2 * p + 2, 3) / 2;
  const tween = (ms, fn, e = ease) => { const my = gen, t0 = clock; return new Promise((res, rej) => jobs.add({ my, rej, step: () => {
    const p = Math.min(1, (clock - t0) / ms); fn(e(p)); if (p >= 1) { res(); return true; } return false; } })); };

  function frame(t) {
    if (last !== null && live()) { const dt = Math.min(64, t - last); clock += dt; onTick(dt); }
    last = t;
    for (const j of [...jobs]) {
      if (j.my !== gen) { jobs.delete(j); j.rej(STOP); }
      else if (live() && j.step()) jobs.delete(j);
    }
    progress();
    requestAnimationFrame(frame);
  }

  // ---------- scene helpers ----------
  const ds = o => Object.assign(stage.dataset, o);
  const fmt = s => { s = Math.max(0, Math.round(s)); const h = Math.floor(s / 3600), m = Math.floor(s / 60) % 60, x = String(s % 60).padStart(2, "0");
    return h ? `${h}:${String(m).padStart(2, "0")}:${x}` : `${m}:${x}`; };
  const pad = s => { const m = Math.floor(s / 60), x = Math.round(s % 60); return `${String(m).padStart(2, "0")}:${String(x).padStart(2, "0")}`; };

  let recSec = 0, recRate = 0;
  const times = [...stage.querySelectorAll(".d-pill .t, .d-hud .t")];
  const showTime = () => times.forEach(e => e.textContent = fmt(recSec));
  function onTick(dt) { if (recRate && stage.dataset.rec === "rec") { recSec += dt * recRate; showTime(); } }
  const tweenRec = (to, ms) => { const from = recSec; recRate = 0; return tween(ms, p => { recSec = from + (to - from) * p; showTime(); }, p => p < .5 ? 2 * p * p : 1 - Math.pow(-2 * p + 2, 2) / 2); };

  function vrect(el) {
    const w = world.getBoundingClientRect(), r = el.getBoundingClientRect(), k = w.width / W;
    return { x: (r.left - w.left) / k, y: (r.top - w.top) / k, w: r.width / k, h: r.height / k };
  }
  function cam(cx, cy, s, ms = 1100) {
    if (reduced) { cx = W / 2; cy = H / 2; s = 1; }
    s = Math.max(1, s);
    const tx = Math.min(0, Math.max(W - W * s, W / 2 - cx * s)), ty = Math.min(0, Math.max(H - H * s, H / 2 - cy * s));
    world.style.transitionDuration = ms + "ms";
    world.style.transform = `translate(${tx}px, ${ty}px) scale(${s})`;
    cursor.style.setProperty("--k", (1 / Math.pow(s, .55)).toFixed(3));
    cursor.querySelector("svg").style.transitionDuration = ms + "ms";
  }
  const camTo = (el, s, ms, dx = 0, dy = 0) => { const r = vrect(el); cam(r.x + r.w / 2 + dx, r.y + r.h / 2 + dy, s, ms); };
  const camOut = ms => cam(W / 2, H / 2, 1, ms);

  const cursorAt = (x, y) => { cursor.style.transform = `translate(${x}px, ${y}px)`; };
  async function moveTo(el, ms = 700, dx = 0, dy = 0) {
    const r = vrect(el); cursor.style.transitionDuration = ms + "ms";
    cursorAt(r.x + r.w / 2 + dx, r.y + r.h / 2 + dy);
    await sleep(ms + 40);
  }
  async function click(el) {
    const m = /translate\(([-\d.]+)px, ([-\d.]+)px\)/.exec(cursor.style.transform);
    if (m) { const rp = document.createElement("i"); rp.className = "d-ripple"; rp.style.left = m[1] + "px"; rp.style.top = m[2] + "px"; world.appendChild(rp); setTimeout(() => rp.remove(), 700); }
    cursor.classList.add("down"); el && el.classList.add("d-press");
    await sleep(150);
    cursor.classList.remove("down"); el && el.classList.remove("d-press");
    await sleep(90);
  }

  const capEl = $("#dCap"); let capTok = 0;
  function cap(text) {
    const tok = ++capTok; capEl.classList.add("out");
    setTimeout(() => { if (tok !== capTok) return; capEl.textContent = text; if (text) capEl.classList.remove("out"); }, 230);
  }

  // ---------- content ----------
  const mini = (title, a) => `<div class="d-mini" style="--a:${a}"><h5>${title}</h5><i></i><i></i><i></i><s></s></div>`;
  const AUDIO = `<div class="d-audio"><svg viewBox="0 0 24 24"><path d="M4 10v4M8 7v10M12 4v16M16 7v10M20 10v4"/></svg></div>`;
  const RECS = [
    { id: "bio", title: "Biology — Week 4", when: "Today at 9:41 AM", len: "48:12", secs: 2892, size: "412 MB", res: "3456×2234", th: mini("Photosynthesis", "#34c759"), video: "HEVC · 30 fps", audio: "Mic + system audio" },
    { title: "History Seminar — The Silk Road", when: "Yesterday at 2:00 PM", len: "52:30", size: "446 MB", res: "1920×1080", th: mini("The Silk Road", "#c8a165"), video: "HEVC · 30 fps", audio: "Mic + system audio" },
    { title: "Calculus II — Integration by Parts", when: "Monday at 10:05 AM", len: "1:14:05", size: "630 MB", res: "1920×1080", th: mini("∫ u dv = uv − ∫ v du", "#0a84ff"), video: "HEVC · 30 fps", audio: "Mic" },
    { title: "Chemistry Lab — Titration", when: "Monday at 8:30 AM", len: "38:44", size: "1.1 GB", res: "1920×1080", th: `<div class="d-cam"></div>`, video: "H.264 · 30 fps", audio: "Mic" },
    { title: "Arabic Grammar — Lesson 12", when: "Sunday at 7:15 PM", len: "45:10", size: "41 MB", res: "Audio", th: AUDIO, video: "—", audio: "Mic · AAC" },
  ];
  const list = $("#dList");
  list.innerHTML = RECS.map((r, i) => `<div class="d-r${i === 0 ? " new" : ""}" data-i="${i}"><div class="d-th">${r.th}<em>${r.len}</em></div>
    <div><b>${r.title}</b><small>${r.when}</small><small>${r.len} · ${r.size} · ${r.res}</small></div></div>`).join("");
  const rows = [...list.children], newRow = rows[0];
  const detail = $("#dDetail");
  function showDetail(i) {
    const r = RECS[i];
    rows.forEach(e => e.classList.toggle("sel", +e.dataset.i === i));
    $("#dDetThumb").innerHTML = r.th;
    $("#dDetTitle").textContent = r.title;
    $("#dDetMeta").innerHTML = [["Recorded", r.when], ["Length", r.len], ["File size", r.size + " · MOV"], ["Resolution", r.res], ["Video", r.video], ["Audio", r.audio]]
      .map(([k, v]) => `<span>${k}</span><span>${v}</span>`).join("");
  }

  // Waveform: speech with pauses between sentences.
  const wave = $("#dWave"), head = $("#dHead");
  const SIL = [[13, 20], [38, 43], [57, 66], [84, 89], [104, 113], [126, 130]];
  let seed = 11; const rnd = () => (seed = (seed * 16807) % 2147483647) / 2147483647;
  for (let i = 0; i < 140; i++) {
    const s = SIL.some(([a, b]) => i >= a && i <= b), b = document.createElement("b");
    b.style.height = (s ? 3 + rnd() * 4 : 30 + rnd() * 62) + "%";
    if (s) b.className = "s";
    wave.insertBefore(b, head);
  }

  const nameBox = $("#dName"), nameV = nameBox.querySelector(".v");
  const summary = { screen: "Screen · Mic · System audio", screencam: "Screen + Camera · Mic · System audio" };
  const slides = $("#dSlides"), hud = $("#dHud");
  const setName = v => { nameV.textContent = v; nameBox.classList.toggle("has", !!v); };
  const setMode = m => { ds({ mode: m }); $("#dSummary").textContent = summary[m]; };

  // ---------- chapter start states ----------
  function base() {
    ds({ rec: "idle", win: "show", view: "record", editor: "closed", menu: "closed" });
    setMode("screen"); setName(""); nameBox.classList.remove("focus");
    $("#dApp").textContent = "ClassRecorder";
    recSec = 0; recRate = 0; showTime(); hud.classList.remove("saving");
    slides.dataset.b = "2";
    newRow.classList.remove("show", "flash"); showDetail(1);
    $("#dCount").textContent = "4"; $("#dLibFoot").textContent = "4 recordings · 3h 30m · 1.8 GB";
    $("#dCountdown").classList.remove("show");
    wave.classList.remove("marked", "cut"); head.style.left = "10px";
    $("#dSpeedBtn").textContent = "1× speed ⌄"; $("#dSp1").classList.add("cur"); $("#dSp15").classList.remove("cur", "hov");
    $("#dDur").textContent = "48:12 → 48:12"; $("#dDurNote").textContent = "No changes yet"; $("#dPos").textContent = "00:00 / 48:12";
    $("#dSave").classList.remove("ready"); $("#dToast").classList.remove("show");
  }
  const libraryWithNew = () => {
    ds({ view: "library" }); newRow.classList.add("show"); showDetail(0);
    $("#dCount").textContent = "5"; $("#dLibFoot").textContent = "5 recordings · 4h 18m · 2.2 GB";
  };
  const SETUP = [
    () => { base(); camOut(0); cursorAt(1060, 640); },
    () => { base(); setMode("screencam"); setName("Biology — Week 4"); ds({ rec: "rec", win: "hide" }); $("#dApp").textContent = "Slides";
            recSec = 4; recRate = .001; showTime(); camTo($("#dStatus"), 3.1, 0); cursorAt(1180, 520); },
    () => { base(); setMode("screencam"); setName("Biology — Week 4"); ds({ win: "hide" }); $("#dApp").textContent = "Slides"; slides.dataset.b = "4";
            camOut(0); cursorAt(1330, 120); },
    () => { base(); setMode("screencam"); libraryWithNew(); ds({ editor: "open" }); camOut(0); cursorAt(720, 760); },
  ];

  // ---------- chapters ----------
  const CH = [
    async function record() {
      cap("Pick what to record");
      await sleep(300);
      camTo($("#dModes"), 1.55, 1200);
      await moveTo($(".d-mode[data-m=screencam]"), 850, 30, 20);
      await click($(".d-mode[data-m=screencam]")); setMode("screencam");
      await sleep(250);
      cap("Name it, or don't. It's optional");
      await moveTo(nameBox, 600, -200, 0); await click(); nameBox.classList.add("focus");
      for (const ch of "Biology — Week 4") { setName(nameV.textContent + ch); await sleep(38 + (ch === " " ? 30 : 0)); }
      await sleep(250);
      cap("One click to start");
      camTo($("#dStart"), 1.9, 1100);
      await moveTo($("#dStart"), 900, 20, 4);
      nameBox.classList.remove("focus");
      await click($("#dStart"));
      cap("A 3-2-1 countdown so you're ready");
      ds({ win: "hide" }); camOut(900); $("#dApp").textContent = "Slides";
      const cd = $("#dCountdown");
      await sleep(350); cd.classList.add("show");
      for (const n of [3, 2, 1]) { cd.innerHTML = `<span>${n}</span>`; await sleep(560); }
      cd.classList.remove("show");
      ds({ rec: "rec" }); recSec = 0; recRate = .001; showTime();
      cursorAt(1180, 520);
      await sleep(600);
      cap("A live timer in your menu bar. You can't miss it");
      camTo($("#dStatus"), 3.1, 1200);
      await sleep(2000);
    },
    async function pause() {
      cap("Floating controls stay on top of every app");
      camTo(hud, 2.2, 1100, 0, 60);
      await sleep(850);
      cap("Hour-long classes? No problem");
      slides.dataset.b = "3";
      await tweenRec(31 * 60 + 24, 1300);
      slides.dataset.b = "4";
      cap("Pause for the break. It's left out of the file");
      await moveTo($("#dPause"), 650); await click($("#dPause")); ds({ rec: "paused" });
      await sleep(500);
      camTo($("#dStatus"), 3.1, 900);
      await sleep(1250);
      camTo(hud, 2.2, 900, 0, 60);
      await sleep(600);
      await click($("#dPause")); ds({ rec: "rec" });
      cap("Resume, and stop when class ends");
      await tweenRec(48 * 60 + 12, 1300);
      await moveTo($("#dStop"), 500); await click($("#dStop"));
      hud.classList.add("saving"); await sleep(500);
      ds({ rec: "idle" }); hud.classList.remove("saving");
      await sleep(300);
    },
    async function library() {
      cap("Every class, in one place");
      camOut(1000);
      $("#dApp").textContent = "ClassRecorder";
      ds({ win: "show", view: "library" });
      await sleep(850);
      newRow.classList.add("show", "flash"); showDetail(0); detail.classList.add("swap");
      $("#dCount").textContent = "5"; $("#dLibFoot").textContent = "5 recordings · 4h 18m · 2.2 GB";
      await sleep(250); detail.classList.remove("swap");
      await sleep(300);
      camTo(list, 1.75, 1200, 0, -170);
      await moveTo(newRow, 850, 40, 0);
      await sleep(400);
      cap("When, how long and how big, at a glance");
      camTo($("#dDetMeta"), 1.9, 1100, 0, 20);
      await sleep(1500);
      cap("Then make it shorter");
      camTo($("#dEditBtn"), 2.1, 900, 120, -60);
      await moveTo($("#dEditBtn"), 800);
      await click($("#dEditBtn"));
      ds({ editor: "open" });
      await sleep(300);
    },
    async function edit() {
      cap("Simple, fast editing");
      camOut(900);
      await sleep(900);
      camTo(wave, 1.55, 1100, 0, 40);
      await moveTo($("#dSilence"), 900);
      cap("Remove every silence in one click");
      await click($("#dSilence"));
      wave.classList.add("marked");
      await sleep(650);
      wave.classList.add("cut");
      $("#dSave").classList.add("ready");
      await tween(1000, p => { $("#dDur").textContent = `48:12 → ${fmt(2892 - 692 * p)}`; });
      $("#dDurNote").textContent = "11m 32s of silence removed";
      await sleep(700);
      cap("Speed it up. Voices still sound natural");
      await moveTo($("#dSpeedBtn"), 700);
      await click($("#dSpeedBtn")); ds({ menu: "open" });
      await sleep(350);
      await moveTo($("#dSp15"), 450); $("#dSp15").classList.add("hov");
      await sleep(200); await click(); ds({ menu: "closed" });
      $("#dSpeedBtn").textContent = "1.5× speed ⌄"; $("#dSp1").classList.remove("cur"); $("#dSp15").classList.add("cur");
      await tween(900, p => { $("#dDur").textContent = `48:12 → ${fmt(2200 - 733 * p)}`; });
      $("#dDurNote").textContent = "11m 32s of silence removed · 1.5× speed";
      head.style.transition = "left 2.6s linear"; head.style.left = "calc(100% - 12px)";
      await sleep(600);
      cap("Saved as a new file. Your original stays untouched");
      camTo($("#dFoot"), 1.9, 1000, 260, 0);
      await moveTo($("#dSave"), 800);
      await click($("#dSave"));
      $("#dToast").classList.add("show");
      camTo($("#dSheet"), 1.15, 1000, 0, -200);
      await sleep(1800);
      cap("");
      camOut(1000);
      await sleep(1200);
    },
  ];

  // ---------- runner ----------
  const chapBtns = [...document.querySelectorAll(".d-ctl[data-ch]")];
  const DUR = [9800, 8600, 5700, 12900]; // refined after each full pass
  let chapter = 0, chapterStart = 0;
  function progress() {
    chapBtns.forEach((b, i) => {
      const p = i === chapter ? Math.min(1, (clock - chapterStart) / DUR[i]) : 0;
      b.firstElementChild.style.width = (p * 100).toFixed(2) + "%";
    });
  }
  function instant(fn) { stage.classList.add("instant"); fn(); void stage.offsetWidth; stage.classList.remove("instant"); }

  async function run(i, jump) {
    const my = ++gen;
    try {
      if (jump) {
        const fade = $("#dFade"); fade.style.opacity = 1; cap("");
        await sleep(360);
        instant(SETUP[i]);
        fade.style.opacity = 0;
        await sleep(200);
      }
      chapter = i; chapterStart = clock;
      chapBtns.forEach((b, k) => b.classList.toggle("on", k === i));
      await CH[i]();
      DUR[i] = clock - chapterStart;
    } catch (e) { if (e === STOP) return; throw e; }
    if (my === gen) run((i + 1) % CH.length, i === CH.length - 1);
  }

  const playBtn = $("#dPlay");
  function setPlaying(v) {
    playing = v;
    stage.classList.toggle("paused", !v);
    playBtn.classList.toggle("is-paused", !v);
    playBtn.setAttribute("aria-label", v ? "Pause demo" : "Play demo");
  }
  playBtn.addEventListener("click", () => setPlaying(!playing));
  stage.addEventListener("click", () => setPlaying(!playing));
  chapBtns.forEach((b, i) => b.addEventListener("click", () => { setPlaying(true); run(i, true); }));

  new IntersectionObserver(es => { visible = es[0].isIntersecting; }, { threshold: .15 }).observe(stage);
  document.addEventListener("visibilitychange", () => { if (document.hidden) last = null; });

  instant(SETUP[0]);
  setPlaying(playing);
  requestAnimationFrame(frame);
  run(0, false);
})();
