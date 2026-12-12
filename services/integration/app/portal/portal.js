/* Operator portal (step 16).
 *
 * Two modes, one page:
 *   Live  (served by the integration service at /portal): sign in, then everything comes from the real API.
 *         The API enforces each role; this page only shows what the API returns.
 *   Demo  (GitHub Pages, or ?demo): an interactive replay for people who can't run the lab. It starts from data
 *         recorded from the real stack (demo/data.js, built by tools/build-demo-data.py) and replays incidents
 *         with the timings measured in the benchmark runs. Nothing is invented: every number has a source.
 *
 * Safety: data is written with textContent only (never innerHTML), and the page's Content-Security-Policy
 * allows only its own scripts.
 */
"use strict";

const DEMO = location.hostname.endsWith("github.io") || new URLSearchParams(location.search).has("demo");
const D = window.DEMO_DATA;
const AUTHOR_LINKEDIN = "https://www.linkedin.com/in/anfernee-edingbourgh";
const SPEED = 8;   // demo replays run 8x faster than real time; the clock shows the real measured seconds

// Mirror of authz.py's role table, used only by the demo (the live API makes its own decisions).
const PERMISSIONS = {
  viewer: ["events:read", "cameras:read", "devices:read"],
  operator: ["events:read", "cameras:read", "cameras:onboard", "devices:read"],
  admin: ["events:read", "cameras:read", "cameras:onboard", "audit:read", "devices:read"],
};
const ZONES = [["data_hall_a", "Data hall A"], ["data_hall_b", "Data hall B"], ["loading_dock", "Loading dock"], ["perimeter", "Perimeter"]];
const TYPE_LABEL = { door_sensor: "Door sensor", badge_reader: "Badge reader", motion_sensor: "Motion sensor", temperature_sensor: "Temperature sensor" };
const MODE_TEXT = {
  crash: { name: "Crash", what: "software crash: the connection drops", how: "the broker published its Last Will at once" },
  hang: { name: "Power cut", what: "power or network cut: no goodbye", how: "the broker heard nothing for 15 s (keepalive) and published its Last Will" },
  silent: { name: "Frozen sensor", what: "still connected, but the sensor froze", how: "the integration service saw 3 heartbeats missed in a row" },
};

const $ = (id) => document.getElementById(id);
function el(tag, props = {}, ...children) {
  const node = document.createElement(tag);
  for (const [k, v] of Object.entries(props)) {
    if (k === "class") node.className = v;
    else if (k === "text") node.textContent = v;
    else if (k.startsWith("on")) node.addEventListener(k.slice(2), v);
    else node.setAttribute(k, v);
  }
  for (const c of children) if (c != null) node.append(c instanceof Node ? c : document.createTextNode(String(c)));
  return node;
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const hhmmss = (iso) => (iso ? new Date(iso).toISOString().slice(11, 19) : "");
const nowIso = () => new Date().toISOString();
const fmt = (s) => (s == null ? "?" : `${Number(s).toFixed(1)} s`);

const state = {
  token: null, user: null, role: null,
  devices: new Map(), cameras: [], events: [], audit: [], heal: [], deploys: [],
  alerts: [], dark: new Set(), frozen: new Set(), darkSince: new Map(), selected: null, busy: false, evidence: null,
};

// Demo footage: short clips of the exact video the lab's virtual cameras streamed to Frigate (CC0, see stack/media/ATTRIBUTION.md).
const FOOTAGE = new Set(["front_gate", "loading_dock", "parking_lot"]);
const footageFor = (c) => [c.stream?.split("/").pop(), c.camera].find((n) => FOOTAGE.has(n)) || null;

/* ---------------------------------------------------------------- live API */
async function api(path, options = {}) {
  const headers = { "Content-Type": "application/json", ...(options.headers || {}) };
  if (state.token) headers.Authorization = `Bearer ${state.token}`;
  const resp = await fetch(path, { ...options, headers });
  if (resp.status === 401 && path !== "/token") { signOut(); throw new Error("session expired"); }
  const body = resp.headers.get("content-type")?.includes("json") ? await resp.json() : null;
  if (!resp.ok) { const err = new Error(body?.detail ? JSON.stringify(body.detail) : resp.statusText); err.status = resp.status; err.body = body; throw err; }
  return body;
}
function decodeClaims(token) {
  const part = token.split(".")[1].replace(/-/g, "+").replace(/_/g, "/");
  return JSON.parse(atob(part + "=".repeat((4 - (part.length % 4)) % 4)));
}
function can(permission) { return (PERMISSIONS[state.role] || []).includes(permission); }

/* ---------------------------------------------------------------- audit hash chain (same as store.py) */
async function sha256Hex(text) {
  const buf = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, "0")).join("");
}
const AUDIT_FIELDS = ["time_utc", "user", "role", "action", "target", "result", "detail", "client"];
const entryHash = (prev, e) => sha256Hex([prev, ...AUDIT_FIELDS.map((f) => String(e[f]))].join("\x1f"));

async function verifyChain(entries) {
  // entries oldest first. The first entry's prev_hash is taken as given (the page holds the latest part of the log).
  let prev = entries.length ? entries[0].prev_hash : "";
  for (const e of entries) {
    if (e.prev_hash !== prev || (await entryHash(e.prev_hash, e)) !== e.entry_hash) return { intact: false, entries: entries.length, first_bad_id: e.id };
    prev = e.entry_hash;
  }
  return { intact: true, entries: entries.length };
}

async function demoAudit(action, target, result, detail = "") {
  const last = state.audit[state.audit.length - 1];
  const e = { id: (last?.id || 0) + 1, time_utc: nowIso(), user: state.user, role: state.role, action, target,
              result, detail: detail.slice(0, 500), client: "portal-demo", prev_hash: last?.entry_hash || "0".repeat(64) };
  e.entry_hash = await entryHash(e.prev_hash, e);
  state.audit.push(e);
  renderAudit(e.id);
}

/* ---------------------------------------------------------------- rendering */
function render() {
  renderKpis(); renderCameras(); renderDevices(); renderHeal(); renderEvidence(); renderEvents(); renderAudit();
}

/* Camera wall. Tiles are built once per camera and then only restyled, so the video keeps playing across renders. */
function cameraTile(c) {
  const name = c.camera;
  const clip = DEMO ? footageFor(c) : null;
  let media;
  if (clip) {
    media = el("video", { src: `demo/${clip}.mp4`, poster: `demo/${clip}.jpg`, muted: "", loop: "", autoplay: "", playsinline: "",
                          preload: "auto", "aria-label": `Recorded footage from ${name}` });
    media.muted = true;
  } else if (DEMO) {
    media = el("div", { class: "cam-nofeed", text: `${name} is live in the NVR. This demo has no recorded footage for that stream name.` });
  } else {
    media = el("img", { alt: `Latest frame from ${name}` });
  }
  return el("div", { class: "cam", id: `cam-${name}` }, media,
    el("div", { class: "cam-top" }, el("span", {}, el("span", { class: "cam-state", text: "LIVE" }), " ", el("b", { text: name })),
      el("span", { class: "cam-clock" })),
    el("div", { class: "cam-signal" }, el("b", { text: "NO SIGNAL" }), el("span", { class: "cam-timer" })),
    el("div", { class: "cam-det" }));
}

function renderCameras() {
  const wall = $("camera-wall");
  const names = state.cameras.map((c) => c.camera);
  for (const c of state.cameras) {
    if (!$(`cam-${c.camera}`)) {
      const tile = cameraTile(c);
      if (wall.childElementCount && $("cam-placeholder")) wall.insertBefore(tile, $("cam-placeholder")); else wall.append(tile);
      if (state.ready) tile.classList.add("added");
    }
  }
  // Demo: an empty slot for the camera the onboarding form adds.
  const pending = DEMO && !names.includes("parking_lot");
  if (pending && !$("cam-placeholder")) wall.append(el("div", { class: "cam empty", id: "cam-placeholder",
    text: "parking_lot: not onboarded yet. Use \"Onboard a camera\" below and its feed appears here." }));
  if (!pending) $("cam-placeholder")?.remove();
  for (const name of names) {
    const tile = $(`cam-${name}`);
    const dark = state.dark.has(name), frozen = state.frozen.has(name);
    tile.classList.toggle("dark", dark);
    tile.classList.toggle("frozen", frozen && !dark);
    tile.querySelector(".cam-state").textContent = dark ? "NO SIGNAL" : frozen ? "FROZEN" : "LIVE";
    const v = tile.querySelector("video");
    if (v) { if (frozen || dark) v.pause(); else if (v.paused) v.play().catch(() => {}); }
  }
}

function grabFrame(name) {
  // The real last frame the operator saw, for the evidence panel (same-origin video, so the canvas is readable).
  const v = $(`cam-${name}`)?.querySelector("video");
  if (!v || !v.videoWidth) return `demo/${name}.jpg`;
  const canvas = el("canvas", { width: v.videoWidth, height: v.videoHeight });
  canvas.getContext("2d").drawImage(v, 0, 0);
  try { return canvas.toDataURL("image/jpeg", 0.85); } catch { return `demo/${name}.jpg`; }
}

function tickCameras() {
  const clock = new Date().toISOString().slice(11, 19) + " UTC";
  for (const t of document.querySelectorAll(".cam-clock")) t.textContent = clock;
  for (const [name, since] of state.darkSince) {
    const timer = $(`cam-${name}`)?.querySelector(".cam-timer");
    if (timer) timer.textContent = `No video for ${(((performance.now() - since) / 1000) * (DEMO ? SPEED : 1)).toFixed(0)} s`;
  }
}

let detTurn = 0;
function tickDetections() {
  // Shows the recorded Frigate detections for each camera, one at a time. Labels only: the recording has no box positions.
  const live = state.cameras.filter((c) => !state.dark.has(c.camera) && !state.frozen.has(c.camera));
  if (!live.length) return;
  const c = live[detTurn++ % live.length];
  const evs = state.events.filter((e) => e.camera === c.camera);
  const box = $(`cam-${c.camera}`)?.querySelector(".cam-det");
  if (!box || !evs.length) return;
  const e = evs[detTurn % evs.length];
  box.replaceChildren("Frigate: ", el("b", { text: `${e.label} ${Number(e.score).toFixed(2)}` }), ` ${e.phase === "new" ? "appeared" : "left view"} (recorded ${hhmmss(e.started_utc)})`);
  box.classList.add("show");
  setTimeout(() => box.classList.remove("show"), 3500);
}

function setDark(names, on) {
  for (const n of names) {
    if (on) { state.dark.add(n); if (!state.darkSince.has(n)) state.darkSince.set(n, performance.now()); }
    else { state.dark.delete(n); state.darkSince.delete(n); }
  }
}

function renderKpis() {
  const devs = [...state.devices.values()];
  const online = devs.filter((d) => d.state === "online").length;
  $("k-dev").textContent = online;
  const down = devs.filter((d) => d.state === "offline" || d.state === "silent");
  $("k-dev-note").textContent = down.length ? `${down.length} down: ${down.slice(0, 3).map((d) => `${d.device} (${d.state})`).join(", ")}` : "All reporting in";
  $("k-dev-note").className = "kpi-note " + (down.length ? "status crit" : "status good");
  const cams = state.cameras.map((c) => c.camera);
  const live = cams.filter((c) => !state.dark.has(c)).length;
  $("k-cam").textContent = live;
  $("k-cam-of").textContent = `/ ${cams.length}`;
  $("k-cam-note").textContent = state.dark.size ? `No video: ${[...state.dark].join(", ")}` : "All streaming and recording";
  $("k-cam-note").className = "kpi-note " + (state.dark.size ? "status crit" : "status good");
  const open = DEMO ? state.alerts : down.map((d) => ({ name: "DeviceOffline", target: d.device }));
  $("k-alerts").textContent = open.length;
  $("k-alerts-note").textContent = open.length ? open.map((a) => `${a.name}: ${a.target}`).join(", ") : "Nothing needs attention";
  $("k-alerts-note").className = "kpi-note " + (open.length ? "status warn" : "status good");
  const fixed = state.heal.filter((h) => h.result === "fixed").length;
  const esc = state.heal.filter((h) => h.result === "escalated").length;
  $("k-heal").textContent = fixed;
  $("k-heal-note").textContent = `${esc} sent to a person on purpose`;
}

function renderDevices() {
  const grid = $("device-grid");
  if (!grid.childElementCount) {
    $("device-legend").replaceChildren(
      el("span", { class: "status good", text: "Online" }), el("span", { class: "status warn", text: "Silent (no heartbeat)" }),
      el("span", { class: "status crit", text: "Offline (Last Will)" }));
    for (const [zid, zname] of ZONES) {
      const dots = el("div", { class: "dots" });
      for (const d of [...state.devices.values()].filter((x) => x.zone === zid)) {
        dots.append(el("button", { class: "dot", id: `dot-${d.device}`, type: "button", "aria-label": d.device, title: d.device,
          onclick: () => selectDevice(d.device) }));
      }
      grid.append(el("div", { class: "zone", id: `zone-${zid}` }, el("h4", { id: `zone-title-${zid}` }), dots));
    }
  }
  for (const [zid, zname] of ZONES) {
    const inZone = [...state.devices.values()].filter((x) => x.zone === zid);
    const up = inZone.filter((x) => x.state === "online").length;
    $(`zone-title-${zid}`).replaceChildren(zname + " ", el("span", { class: "muted", text: `${up}/${inZone.length} online` }));
  }
  for (const d of state.devices.values()) {
    const dot = $(`dot-${d.device}`);
    if (!dot) continue;
    dot.className = `dot ${d.state === "online" ? "" : d.state}${d.failing ? " failing" : ""}${state.selected === d.device ? " selected" : ""}`;
    dot.title = `${d.device}: ${d.state}`;
    dot.setAttribute("aria-label", `${d.device}, ${TYPE_LABEL[d.type] || d.type}, ${d.state}`);
  }
  if (state.selected) selectDevice(state.selected, false);
}

function selectDevice(id, toggle = true) {
  if (toggle) state.selected = state.selected === id ? null : id;
  for (const b of document.querySelectorAll(".dot.selected")) b.classList.remove("selected");
  const d = state.devices.get(state.selected);
  if (!d) { $("device-detail").textContent = "Select a device to see its details."; return; }
  $(`dot-${d.device}`)?.classList.add("selected");
  $("device-detail").replaceChildren(
    el("b", { text: d.device }), ` - ${TYPE_LABEL[d.type] || d.type}, ${d.location}. `,
    el("span", { class: `status ${d.state === "online" ? "good" : d.state === "silent" ? "warn" : "crit"}`, text: d.state }),
    d.reason ? ` (${d.reason})` : "", DEMO ? "  Use the buttons below to break this one." : "");
}

function renderHeal() {
  const items = [...state.heal].slice(-14).reverse().map((h) => {
    const cls = h.result === "fixed" ? "good" : h.result === "escalated" ? "warn" : h.result === "running" ? "" : "crit";
    const label = { power_cycle_device: "Power-cycled device", restart_service: "Restarted service", escalate: "Sent to a person" }[h.action] || h.action;
    const detail = h.result === "fixed" ? `Back to healthy ${fmt(h.fix_seconds)} after the alert reached it, verified in Prometheus`
      : h.result === "running" ? "Fix in progress; waiting for Prometheus to confirm" : h.detail || "";
    return el("li", {}, el("div", { class: "row" }, el("span", {}, el("b", { text: `${h.alertname}` }), ` ${h.target}`),
      el("span", { class: `tag ${cls}`, text: h.result })), el("div", { class: "detail", text: `${hhmmss(h.time_utc)}  ${label}. ${detail}` }));
  });
  $("heal-log").replaceChildren(...(items.length ? items : [el("li", { class: "muted", text: "No incidents yet." })]));
}

function renderEvidence() {
  const ev = state.evidence;
  const box = $("evidence");
  if (!ev) {
    box.replaceChildren(el("p", { class: "calm", text: DEMO
      ? "No alert right now. Cut a camera feed (Camera wall) or break a device (Device fleet) and watch this panel fill in."
      : "No alert right now." }));
    return;
  }
  const rows = Object.entries(ev.facts).flatMap(([k, v]) => [el("dt", { text: k }), el("dd", { text: v })]);
  const left = ev.image
    ? el("div", { class: `frame ${ev.dark ? "dark" : ""}` }, el("img", { src: ev.image, alt: `Last frame from ${ev.camera}` }),
         el("span", { text: `${ev.camera} - ${ev.dark ? "no video" : "last frame"}` }))
    : el("div", { class: "frame" }, el("div", { class: "zone" }, el("h4", { text: ev.title }), el("p", { class: "muted small", text: ev.subtitle || "" })));
  box.replaceChildren(left, el("div", {}, el("h3", {}, ev.title + " ", el("span", { class: `tag ${ev.sev}`, text: ev.sevText })), el("dl", {}, ...rows)));
}

function renderEvents() {
  $("events").replaceChildren(...state.events.slice(0, 12).map((e) => el("tr", {},
    el("td", { text: hhmmss(e.started_utc) }), el("td", { text: e.camera }), el("td", { text: e.label }),
    el("td", { text: Number(e.score).toFixed(2) }), el("td", { text: e.phase === "new" ? "appeared" : "left view" }))));
}

function renderAudit(flashId) {
  const body = $("audit");
  if (!can("audit:read")) {
    body.replaceChildren(el("tr", {}, el("td", { colspan: "5", class: "muted",
      text: `403: role ${state.role} may not audit:read. Only admins see the audit log${DEMO ? " (switch role at the top)." : "."}` })));
    $("verify-btn").disabled = true; $("tamper-btn").disabled = true;
    return;
  }
  $("verify-btn").disabled = false; $("tamper-btn").disabled = false;
  body.replaceChildren(...[...state.audit].reverse().slice(0, 12).map((a) => el("tr",
    { class: (a.id === flashId ? "flash" : "") + (a.tampered ? " tampered" : "") },
    el("td", { text: a.id }), el("td", { text: hhmmss(a.time_utc) }), el("td", { text: `${a.user} (${a.role})` }),
    el("td", { text: `${a.action} ${a.target}` }),
    el("td", {}, el("span", { class: `tag ${a.result === "denied" || a.result === "failed" ? "crit" : a.result === "rejected" ? "warn" : "good"}`, text: a.result }),
      a.tampered ? el("span", { class: "small", text: " edited" }) : null))));
}

function renderStatic() {
  const w = D.windows;
  $("windows").replaceChildren(...w.servers.map((s) => el("tr", {}, el("td", { text: s.name }), el("td", { text: s.role }),
    el("td", { text: s.ring }), el("td", {}, el("span", { class: "status good", text: `${w.controls} / ${w.controls} passing` })))));
  $("windows-note").textContent = w.note;
  renderPipeline([]);
  $("results").replaceChildren(...D.results.map((r) => el("tr", {}, el("td", { text: r.what }), el("td", {}, el("b", { text: r.result })),
    el("td", {}, el("a", { href: `${D.repo}/blob/main/${r.evidence}`, target: "_blank", rel: "noopener", text: r.evidence.split("/").pop() })))));
  $("footer").replaceChildren(
    el("div", { class: "credit" }, "Created by ", el("b", { text: "Anfernee Edingbourgh" }), " · ",
      el("a", { href: AUTHOR_LINKEDIN, target: "_blank", rel: "noopener", text: "LinkedIn" }), " · ",
      el("a", { href: D.repo, target: "_blank", rel: "noopener", text: "GitHub" })),
    DEMO ? `Interactive demo. Starting data was recorded from the lab stack on ${D.captured.slice(0, 10)}; incidents replay the medians measured on AWS (8x speed). `
         : "Live portal. Windows fleet, pipeline and results panels show the latest benchmark results. ",
    "Source code, benchmarks and raw data: ", el("a", { href: D.repo, target: "_blank", rel: "noopener", text: D.repo.replace("https://", "") }), ".");
}

function renderPipeline(stages) {
  const names = ["Tests", "Upload", "Build", "Switch", "Smoke test", "Result"];
  $("pipeline").replaceChildren(...names.map((n, i) => el("div", { class: `stage ${stages[i] || ""}`, text: n })));
  const log = state.deploys.length ? state.deploys : D.deploys?.recent || [];
  $("deploy-log").replaceChildren(...[...log].slice(-6).reverse().map((d) => el("li", {},
    el("div", { class: "row" }, el("span", {}, el("b", { text: d.version }), ` from ${d.ref || "main"}`),
      el("span", { class: `tag ${d.result === "deployed" ? "good" : "warn"}`, text: d.result === "deployed" ? "live" : "rolled back" })),
    el("div", { class: "detail", text: d.result === "deployed" ? `Smoke test passed; live ${fmt(d.deploy_s)} after the deploy started`
      : `Smoke test failed (${d.smoke_failure}); previous version restored, bad version live for ${fmt(d.bad_version_live_s)}` }))));
}

/* ---------------------------------------------------------------- demo: replays */
function timeline(title, steps, totalSeconds, panel = "panel-devices") {
  // steps: [{at: seconds, text, run}] ; plays at SPEED x, the clock shows real seconds. Shown in the panel being replayed.
  const box = $("timeline");
  if (box.parentElement.id !== panel) $(panel).append(box);
  box.hidden = false;
  const clock = el("span", { class: "clock", text: "T+0.0 s" });
  const fill = el("div", { class: "fill" });
  const list = el("ol", {}, ...steps.map((s) => el("li", {}, el("span", { class: "t", text: `T+${s.at.toFixed(1)} s` }), s.text)));
  box.replaceChildren(el("div", { class: "row" }, el("b", { text: title }), "  ", el("span", { class: "muted small", text: `replaying measured times at ${SPEED}x speed` })),
    clock, el("div", { class: "bar" }, fill), list);
  return new Promise((resolve) => {
    const start = performance.now();
    let next = 0;
    const tick = () => {
      const t = ((performance.now() - start) / 1000) * SPEED;
      clock.textContent = `T+${Math.min(t, totalSeconds).toFixed(1)} s`;
      fill.style.width = `${Math.min(100, (t / totalSeconds) * 100)}%`;
      while (next < steps.length && steps[next].at <= t) {
        list.children[next].classList.add("done");
        steps[next].run?.();
        next++;
        render();
      }
      if (next < steps.length) requestAnimationFrame(tick); else resolve();
    };
    requestAnimationFrame(tick);
  });
}

function pickDevice() {
  const sel = state.devices.get(state.selected);
  if (sel && sel.state === "online") return sel;
  const online = [...state.devices.values()].filter((d) => d.state === "online");
  return online[Math.floor(Math.random() * online.length)];
}

async function breakDevice(mode) {
  if (state.busy) return;
  state.busy = true;
  const d = pickDevice();
  state.selected = d.device;
  const m = D.measured.detection[mode];
  const heal = D.measured.selfHealing?.device?.[mode];
  const t = MODE_TEXT[mode];
  const alertAt = heal?.alert ?? m.alert;
  const steps = [
    { at: 0, text: `${t.name} injected on ${d.device} (${t.what})`, run: () => { d.failing = true; } },
    { at: m.detect, text: `Detected: ${t.how}`, run: () => {
      d.state = mode === "silent" ? "silent" : "offline"; d.reason = mode === "silent" ? "" : "connection lost"; } },
    { at: alertAt, text: "DeviceOffline alert fired (it waits a full minute, so a short blip never pages anyone)", run: () => {
      state.alerts.push({ name: "DeviceOffline", target: d.device });
      state.evidence = { title: `DeviceOffline: ${d.device}`, sev: "warn", sevText: "Warning", subtitle: d.location, facts: {
        Device: `${d.device} - ${TYPE_LABEL[d.type]}, ${d.location}`, "What happened": t.what,
        "How it was seen": t.how, "Detected after": fmt(m.detect), "Automatic action": heal ? "Self-healing is power-cycling it" : "Waiting for a person" } };
    } },
  ];
  if (heal) {
    steps.push({ at: alertAt + 5, text: "Self-healing received the alert and power-cycled the device", run: () => {
      state.heal.push({ time_utc: nowIso(), alertname: "DeviceOffline", action: "power_cycle_device", target: d.device, result: "running" }); } });
    steps.push({ at: heal.recovered, text: `Back online with no human involved: ${fmt(heal.recovered)} from failure to fixed`, run: () => {
      d.state = "online"; d.failing = false; d.reason = "";
      state.alerts = state.alerts.filter((a) => a.target !== d.device);
      const h = [...state.heal].reverse().find((x) => x.target === d.device && x.result === "running");
      Object.assign(h, { result: "fixed", fix_seconds: heal.recovered - alertAt, time_utc: nowIso() });
      state.evidence.sev = "good"; state.evidence.sevText = "Resolved";
      state.evidence.facts["Automatic action"] = `Power-cycled by self-healing; healthy ${fmt(heal.recovered)} after the failure`;
    } });
  }
  await timeline(`${t.name}: ${d.device}`, steps, steps[steps.length - 1].at, "panel-devices");
  state.busy = false;
}

async function freezeCameraServer() {
  if (state.busy) return;
  state.busy = true;
  const s = D.measured.selfHealing?.service;
  const cams = state.cameras.map((c) => c.camera);
  const first = cams[0];
  let lastFrame = null;
  const steps = [
    { at: 0, text: "Camera server (MediaMTX) frozen: still running, but not answering. Docker's restart policy can't see this. The picture stops on its last frame.", run: () => {
      lastFrame = grabFrame(first); cams.forEach((c) => state.frozen.add(c)); } },
    { at: 10, text: "Cameras go dark", run: () => { setDark(cams, true);
      state.evidence = { title: `CameraOffline: ${first}`, sev: "crit", sevText: "Critical", camera: first, image: lastFrame, dark: true, facts: {
        Camera: first, "What it shows": "Last frame before the feed stopped", "Also firing": "ServiceDown: cameras (the camera server stopped responding)",
        "Automatic action": "Waiting for the alerts" } }; } },
    { at: s.alert, text: "ServiceDown alert fired", run: () => { state.alerts.push({ name: "ServiceDown", target: "cameras" }); } },
    { at: s.alert + 3, text: "Self-healing restarted the camera server through the executor (the only part allowed to touch Docker)", run: () => {
      state.heal.push({ time_utc: nowIso(), alertname: "ServiceDown", action: "restart_service", target: "cameras", result: "running" });
      state.heal.push({ time_utc: nowIso(), alertname: "CameraOffline", action: "escalate", target: first, result: "escalated",
        detail: "a dark camera may be tampering: keep the evidence, send a person" });
      state.evidence.facts["Automatic action"] = "Camera server restarted. The dark camera itself went to a person: it could be tampering, so it is never just restarted.";
    } },
    { at: s.recovered, text: `Cameras streaming again: ${fmt(s.recovered)} from failure to fixed. The camera alert stays with a person to review the footage.`, run: () => {
      setDark(cams, false); state.frozen.clear();
      state.alerts = state.alerts.filter((a) => a.name !== "ServiceDown");
      const h = [...state.heal].reverse().find((x) => x.target === "cameras" && x.result === "running");
      Object.assign(h, { result: "fixed", fix_seconds: s.recovered - s.alert, time_utc: nowIso() });
      state.evidence.dark = false; state.evidence.sev = "warn"; state.evidence.sevText = "Needs review";
    } },
  ];
  await timeline("Freeze the camera server", steps, s.recovered, "panel-cameras");
  state.busy = false;
}

async function cutCamera(name = "front_gate") {
  // A single feed cut: possible tampering. Timings from the camera outage benchmark (10 feed cuts on AWS).
  if (state.busy || !D.measured.cameraOutage || !state.cameras.some((c) => c.camera === name)) return;
  state.busy = true;
  const m = D.measured.cameraOutage;
  const loc = state.cameras.find((c) => c.camera === name)?.location || name;
  $("panel-cameras").scrollIntoView({ block: "nearest", behavior: "smooth" });
  let lastFrame = null;
  const steps = [
    { at: 0, text: `${name} feed cut (someone covers, unplugs or cuts the camera)`, run: () => {
      lastFrame = grabFrame(name); state.frozen.add(name); setDark([name], true);
      state.evidence = { title: `Feed lost: ${name}`, sev: "warn", sevText: "Confirming", camera: name, image: lastFrame, dark: true, facts: {
        Camera: `${name} - ${loc}`, "What it shows": "The last frame before the feed was cut",
        Status: "Frigate gets no frames; the alert rule waits a full minute to confirm it is not a blip" } }; } },
    { at: m.alert, text: "CameraOffline alert fired (1-minute confirmation window plus scrape and rule intervals)", run: () => {
      state.alerts.push({ name: "CameraOffline", target: name });
      state.heal.push({ time_utc: nowIso(), alertname: "CameraOffline", action: "escalate", target: name, result: "escalated",
        detail: "a dark camera may be tampering: keep the evidence, send a person" });
      Object.assign(state.evidence, { title: `CameraOffline: ${name}`, sev: "crit", sevText: "Critical" });
      state.evidence.facts.Status = `Alert fired ${fmt(m.alert)} after the cut`;
      state.evidence.facts["Automatic action"] = "None, on purpose: a dark camera could be tampering. Sent to a person with this frame as evidence.";
    } },
    { at: m.alert, text: "A person takes over. In the benchmark the feed was restored as soon as the alert fired.", run: () => {
      setDark([name], false); state.frozen.delete(name); state.evidence.dark = false; } },
    { at: m.alert + m.clear, text: `Feed back and alert cleared ${fmt(m.clear)} after it returned`, run: () => {
      state.alerts = state.alerts.filter((a) => !(a.name === "CameraOffline" && a.target === name));
      Object.assign(state.evidence, { sev: "warn", sevText: "Needs review" });
      state.evidence.facts.Status = `Feed restored; alert cleared ${fmt(m.clear)} later. The evidence stays for review.`;
    } },
  ];
  await timeline(`Cut the ${name} feed`, steps, m.alert + m.clear, "panel-cameras");
  state.busy = false;
}

function validateCamera(req, existing) {
  // Same rules and messages as validation.py (hand-written).
  const errors = [];
  if (!/^[a-z][a-z0-9_]{2,31}$/.test(req.name)) errors.push("name must be 3 to 32 characters: lowercase letters, digits and _, starting with a letter");
  else if (existing.has(req.name)) errors.push(`camera ${req.name} already exists`);
  const m = /^rtsp:\/\/([a-z0-9.-]+)(:[0-9]{1,5})?\/[a-z0-9_]+$/.exec(req.stream);
  if (!m) errors.push("stream must look like rtsp://host:port/name, with no login or extra parameters");
  else if (m[1] !== "mediamtx") errors.push("stream host must be one of: mediamtx");
  for (const [field, v] of [["location", req.location], ["added_by", state.user]]) {
    if (v.length < 1 || v.length > 64) errors.push(`${field} must be 1 to 64 characters`);
    if (/[,"\r\n]/.test(v)) errors.push(`${field} must not contain commas, quotes or line breaks`);
    if (/^[=+\-@]/.test(v)) errors.push(`${field} must not start with = + - or @`);
  }
  return errors;
}

const ONBOARD_STEPS = [["probe_stream", "Check the stream is a real camera"], ["add_to_frigate", "Add it to the NVR (config saved, NVR restarts)"],
  ["wait_live", "Wait until it is detecting live"], ["wait_monitored", "Wait until Prometheus monitors it"],
  ["wait_recording", "Wait until recordings exist"], ["write_inventory", "Add it to the inventory"]];

async function onboard(ev) {
  ev.preventDefault();
  const req = { name: $("cam-name").value.trim(), stream: $("cam-stream").value.trim(), location: $("cam-location").value.trim() };
  const out = $("onboard-result");
  out.className = "result"; out.textContent = "";
  $("onboard-steps").replaceChildren(...ONBOARD_STEPS.map(([k, label]) => el("li", { id: `step-${k}` }, el("span", { text: label }), el("span", { class: "muted", text: "" }))));
  if (!DEMO) return onboardLive(req, out);
  if (state.busy) return;
  if (!can("cameras:onboard")) {
    await demoAudit("cameras:onboard", "/cameras", "denied", `403 role ${state.role} may not cameras:onboard`);
    out.className = "result crit"; out.textContent = `403 Forbidden: role ${state.role} may not cameras:onboard. The refusal is in the audit log.`;
    return;
  }
  const errors = validateCamera(req, new Set(state.cameras.map((c) => c.camera)));
  if (errors.length) {
    await demoAudit("cameras:onboard", req.name.slice(0, 64), "rejected", errors.join("; "));
    out.className = "result crit"; out.textContent = `422 Rejected before anything changed: ${errors.join("; ")}`;
    return;
  }
  state.busy = true;
  $("onboard-btn").disabled = true;
  await demoAudit("cameras:onboard", req.name, "started", req.stream);
  const med = D.measured.onboarding.steps;
  let total = 0;
  for (const [k] of ONBOARD_STEPS) {
    const li = $(`step-${k}`); li.className = "running";
    await sleep(Math.max(250, (med[k] * 1000) / SPEED));
    total += med[k];
    li.className = "done"; li.lastChild.textContent = `${med[k].toFixed(1)} s`;
  }
  state.cameras.push({ camera: req.name, location: req.location, stream: req.stream, added_utc: nowIso(), added_by: state.user });
  await demoAudit("cameras:onboard", req.name, "onboarded", `${total.toFixed(1)} s`);
  out.className = "result good";
  out.textContent = `201 Onboarded ${req.name} in ${total.toFixed(1)} s (medians of each step; measured median over 10 trials on AWS: ${D.measured.onboarding.median_s} s). It is live, monitored, recording and in the inventory, added_by ${state.user}.`;
  $("onboard-btn").disabled = false;
  state.busy = false;
  render();
}

async function onboardLive(req, out) {
  $("onboard-btn").disabled = true;
  out.textContent = "Onboarding: this waits until the camera is really live, monitored and recording (about a minute)...";
  try {
    const r = await api("/cameras", { method: "POST", body: JSON.stringify(req) });
    const secs = Object.fromEntries((r.steps || []).map((s) => [s.step, s.seconds]));
    for (const [k] of ONBOARD_STEPS) { const li = $(`step-${k}`); li.className = "done"; li.lastChild.textContent = `${secs[k] ?? "?"} s`; }
    out.className = "result good"; out.textContent = `201 Onboarded ${req.name} in ${r.total_seconds} s.`;
  } catch (e) {
    out.className = "result crit"; out.textContent = `${e.status || ""} ${e.message}`;
  }
  $("onboard-btn").disabled = false;
  refreshLive();
}

async function verify() {
  const out = $("verify-result");
  const r = DEMO ? await verifyChain(state.audit) : await verifyChain([...(await api("/audit?limit=200"))].reverse());
  out.className = `result ${r.intact ? "good" : "crit"}`;
  out.textContent = r.intact ? `Intact: all ${r.entries} entries' SHA-256 hashes recomputed in your browser and they match.`
    : `Broken at entry #${r.first_bad_id}: it was changed after it was written. Every entry after it is now suspect.`;
}

function tamper() {
  const candidates = state.audit.filter((a) => a.result === "denied" || a.result === "failed");
  const target = candidates[Math.floor(candidates.length / 2)] || state.audit[Math.floor(state.audit.length / 2)];
  target.result = "ok"; target.detail = ""; target.tampered = true;
  $("verify-result").className = "result"; $("verify-result").textContent = `Entry #${target.id} was edited to hide a refusal (result changed to ok). Now verify the chain.`;
  renderAudit(target.id);
}

async function deploy(kind) {
  if (state.busy) return;
  state.busy = true;
  const m = D.deploys;
  const version = Math.random().toString(16).slice(2, 14);
  const stages = [];
  const step = async (i, cls, ms) => { stages[i] = "running"; renderPipeline(stages); await sleep(ms); stages[i] = cls; renderPipeline(stages); };
  await step(0, "pass", 900); await step(1, "pass", 500); await step(2, "pass", 900); await step(3, "pass", 500);
  if (kind === "good") {
    await step(4, "pass", 900); stages[5] = "pass"; renderPipeline(stages);
    state.deploys.push({ version, ref: "main", result: "deployed", deploy_s: m.deploy_s_median });
  } else {
    await step(4, "fail", 1200); stages[5] = "rollback"; renderPipeline(stages);
    await sleep(800);
    state.deploys.push({ version, ref: "demo/broken-release", result: "rolled_back", smoke_failure: m.smoke_failure, bad_version_live_s: m.bad_live_s_median });
  }
  renderPipeline(stages);
  state.busy = false;
}

/* ---------------------------------------------------------------- start-up */
function loadDemo() {
  state.user = "operator"; state.role = "operator";
  for (const d of D.devices) state.devices.set(d.device, { ...d, state: "online", reason: "" });
  state.cameras = D.snapshot.cameras.map((c) => ({ ...c }));
  state.events = D.snapshot.events;
  state.audit = [...D.snapshot.audit].reverse();
  state.heal = [...D.snapshot.remediation].reverse().filter((h) => h.result !== "running");
  $("mode-banner").hidden = false;
  $("mode-banner").replaceChildren(el("b", { text: "Interactive demo" }), ", created by ", el("b", { text: "Anfernee E." }),
    " Starts from data recorded from the real lab stack and replays incidents with the timings measured on AWS. Use ",
    el("b", { text: "Take the tour" }), " for a 3-minute guided walkthrough.");
  $("role-select").hidden = false;
  $("role-select").value = state.role;
  $("user-label").textContent = "Signed in as";
  $("break-controls").hidden = false; $("tamper-btn").hidden = false;
  $("deploy-controls").hidden = !D.deploys;                       // only replays what was measured
  document.querySelectorAll('[data-break="service"]').forEach((b) => { b.hidden = !D.measured.selfHealing; });
  $("cut-btn").hidden = !D.measured.cameraOutage;
  $("camera-controls").hidden = false;
  $("cam-sub").textContent = "Recorded footage: three views cut from the street scene Frigate analysed on AWS";
  $("cam-note").textContent = "Footage: one recorded street-crossing video (CC0, Wikimedia Commons), cropped into three separate views and played as "
    + "virtual RTSP cameras, the stand-in for physical cameras. Detection labels are recorded Frigate events for each camera; "
    + "their timing is not synced to these clips.";
  $("app").hidden = false;
  renderStatic(); render();
  state.ready = true;
  startCameraClocks();
}

function startCameraClocks() {
  tickCameras();
  setInterval(tickCameras, 250);
  setInterval(tickDetections, 4500);
}

async function refreshCameraFrames() {
  // Live mode: the latest frame of each camera, through the authenticated snapshot endpoint (refreshed with each poll).
  for (const c of state.cameras) {
    const img = $(`cam-${c.camera}`)?.querySelector("img");
    if (!img) continue;
    try {
      const resp = await fetch(`/cameras/${encodeURIComponent(c.camera)}/snapshot`, { headers: { Authorization: `Bearer ${state.token}` } });
      if (!resp.ok) { setDark([c.camera], true); continue; }
      setDark([c.camera], false);
      const old = img.src;
      img.src = URL.createObjectURL(await resp.blob());
      if (old.startsWith("blob:")) URL.revokeObjectURL(old);
    } catch { setDark([c.camera], true); }
  }
}

function switchRole(role) {
  state.role = role; state.user = role;
  $("role-select").value = role;
  render();
}

async function refreshLive() {
  try {
    const [devices, events, heal, cameras] = await Promise.all([api("/devices"), api("/events?limit=20"),
      api("/remediation?limit=30").catch(() => []), api("/cameras")]);
    for (const d of devices) state.devices.set(d.device, { ...(state.devices.get(d.device) || {}), ...d });
    state.events = events; state.heal = [...heal].reverse(); state.cameras = cameras;
    if (can("audit:read")) state.audit = [...(await api("/audit?limit=60"))].reverse();
    const latest = [...state.heal].reverse().find((h) => h.result === "escalated" || h.result === "fixed" || h.result === "failed");
    if (latest) await liveEvidence(latest);
    render();
    await refreshCameraFrames();
    renderCameras(); renderKpis();
  } catch (e) { console.warn(e); }
}

async function liveEvidence(h) {
  const facts = { Alert: h.alertname, Target: h.target, "Alert started": hhmmss(h.alert_started_utc), "Automatic action": h.result === "fixed"
    ? `${h.action} - healthy ${fmt(h.fix_seconds)} later` : `${h.result}: ${h.detail || ""}` };
  const ev = { title: `${h.alertname}: ${h.target}`, sev: h.result === "fixed" ? "good" : "warn", sevText: h.result, facts };
  if (h.alertname === "CameraOffline" && state.cameras.some((c) => c.camera === h.target)) {
    if (state.evidence?.camera !== h.target) {
      const resp = await fetch(`/cameras/${encodeURIComponent(h.target)}/snapshot`, { headers: { Authorization: `Bearer ${state.token}` } });
      if (resp.ok) { ev.image = URL.createObjectURL(await resp.blob()); ev.camera = h.target; }
    } else { ev.image = state.evidence.image; ev.camera = h.target; }
  }
  state.evidence = ev;
}

async function signIn(ev) {
  ev.preventDefault();
  $("login-error").textContent = "";
  try {
    const r = await api("/token", { method: "POST", body: JSON.stringify({ username: $("username").value, password: $("password").value }) });
    state.token = r.access_token;
    const c = decodeClaims(state.token);
    state.user = c.sub; state.role = c.role;
    $("password").value = "";
    $("login").hidden = true; $("app").hidden = false; $("logout-btn").hidden = false;
    $("user-label").textContent = `Signed in as ${state.user} - role: ${state.role}`;
    renderStatic();
    $("cam-sub").textContent = "Latest frame from each camera, refreshed every 5 seconds";
    await refreshLive();
    state.ready = true;
    if (!state.clocks) { state.clocks = true; startCameraClocks(); }
    state.poll = setInterval(refreshLive, 5000);
  } catch (e) { $("login-error").textContent = e.status === 401 ? "Wrong username or password." : `Sign-in failed: ${e.message}`; }
}

function signOut() {
  clearInterval(state.poll);
  state.token = null;
  $("app").hidden = true; $("login").hidden = false;
}

document.addEventListener("DOMContentLoaded", () => {
  $("onboard-form").addEventListener("submit", onboard);
  $("verify-btn").addEventListener("click", verify);
  $("tamper-btn").addEventListener("click", tamper);
  $("role-select").addEventListener("change", (e) => switchRole(e.target.value));
  $("cut-btn").addEventListener("click", () => cutCamera("front_gate"));
  for (const b of document.querySelectorAll("[data-break]")) b.addEventListener("click", () => (b.dataset.break === "service" ? freezeCameraServer() : breakDevice(b.dataset.break)));
  for (const b of document.querySelectorAll("[data-deploy]")) b.addEventListener("click", () => deploy(b.dataset.deploy));
  $("logout-btn").addEventListener("click", signOut);
  $("login-form").addEventListener("submit", signIn);
  if (DEMO) loadDemo(); else $("login").hidden = false;
});

// Used by the guided tour (tour.js).
window.Portal = { DEMO, state, breakDevice, freezeCameraServer, cutCamera, switchRole, tamper, verify, deploy,
  onboardDemo: () => $("onboard-form").requestSubmit(), isBusy: () => state.busy };
