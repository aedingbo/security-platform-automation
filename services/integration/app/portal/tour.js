/* Guided tour: highlights one part of the portal at a time, explains what it is and why it matters, names
 * the job requirement it answers, and offers a "try it" action. Arrow keys move, Esc exits.
 * All tour text is fixed text written here (never data), so building it with innerHTML is safe.
 */
"use strict";
(() => {
  const P = window.Portal;
  const $ = (id) => document.getElementById(id);
  const waitIdle = async () => { while (P.isBusy()) await new Promise((r) => setTimeout(r, 200)); };

  const STEPS = [
    { target: null, title: "Site-in-a-Pipeline: a data center's physical security platform, built as code",
      body: `<p>Data centers are full of cameras, door sensors, badge readers and the Windows servers that run them.
             Usually a team builds and runs all of it by hand. This platform does it with code:</p>
             <ul><li>one Terraform run builds the whole site on AWS</li>
             <li>it watches every camera and device</li>
             <li>it fixes common failures by itself</li>
             <li>it gives the security team a portal like this one</li></ul>
             <p>This page is an <b>interactive replay</b>. It starts from data recorded from the real lab and replays incidents
             with the timings measured in the benchmarks. About 3 minutes; press <b>Next</b> or the right arrow key.</p>` },
    { target: "site-chip", title: "One site = one Terraform run",
      body: `<p>Everything behind this page was created by Terraform in one run:</p>
             <ul><li>a private network</li><li>3 hardened Windows servers</li>
             <li>a Linux security host with no inbound ports (operators reach it through AWS Systems Manager)</li></ul>
             <p>A Windows server build went from 14.7 minutes and 45 manual steps to 2.4 minutes and 1 command.</p>`,
      jd: "Infrastructure as code that stands up a site's security platform" },
    { target: "kpis", title: "The site at a glance",
      body: `<p>Four numbers a security lead checks first: devices reporting in, cameras streaming, open alerts, and how
             many incidents the platform fixed on its own. Each one is backed by Prometheus metrics, and the alerts
             go through Alertmanager.</p>`,
      jd: "Monitoring with Prometheus and Grafana" },
    { target: "panel-cameras", title: "The camera wall",
      body: `<p>This is the footage the lab's cameras streamed to Frigate, the open-source video recorder standing in for a
             commercial system like Genetec. Frigate watches each feed and reports detections, which flash on the video.</p>
             <p>Press the button to cut the front gate camera, as someone tampering with it would. The picture stops on its last
             frame, goes dark, and after a deliberate one-minute check the CameraOffline alert fires (84.3 s median in 10 trials on AWS).
             It is <b>never</b> fixed automatically: a person gets the last frame as evidence.</p>`,
      try: { label: "Cut the front_gate feed", run: () => P.cutCamera("front_gate") },
      jd: "Physical security platforms: cameras and video management" },
    { target: "panel-devices", title: "100 IoT devices, three ways to notice a failure",
      body: `<p>Each dot is a simulated door sensor, badge reader, motion or temperature sensor talking MQTT, like real
             hardware. Failures are caught in three layers:</p>
             <ul><li><b>Crash:</b> the broker publishes the device's <i>Last Will</i> (1.0 s median)</li>
             <li><b>Power cut:</b> the broker's keepalive times out (15.1 s)</li>
             <li><b>Frozen sensor:</b> still connected, but heartbeats stop; only the platform can catch this (27.5 s)</li></ul>
             <p>Measured over 30 failures injected on AWS, all detected, with 0 false alarms.</p>`,
      jd: "IoT and access-control device fleets" },
    { target: "panel-devices", title: "Try it: break a device",
      body: `<p>Press <b>Break a device</b>. A device will lose power. Watch it go red, the alert fire, and self-healing
             power-cycle it, all with no person involved. The clock shows the real measured seconds, replayed 8x faster.</p>`,
      try: { label: "Break a device", run: () => P.breakDevice("hang") },
      jd: "Automate remediation and reduce on-call load" },
    { target: "panel-heal", title: "Self-healing, with judgment",
      body: `<p>Alerts go to a remediation service that fixes what is safe to fix: it power-cycles dead devices and
             restarts frozen services. It verifies each fix in Prometheus before calling it done.</p>
             <p>Some things are <b>never</b> auto-fixed:</p>
             <ul><li>A dark camera may be someone tampering with it, so it goes to a person with the evidence.</li>
             <li>Many devices failing at once is a network or power fault.</li></ul>
             <p>It also gives up after 3 fixes in 30 minutes, because a fix that keeps being needed is hiding a real problem.</p>
             <p>On AWS, 38 of 38 injected device and service failures were fixed with no person involved, healthy again in about 95 s.</p>`,
      jd: "Automated remediation; less manual on-call work" },
    { target: "panel-evidence", title: "What caused this alert",
      body: `<p>Instead of only "camera offline", the alert comes with its evidence: the last frame before the feed went
             dark, what else was firing, and what the platform already did about it.</p>
             <p>Press the button to freeze the camera server. Every feed freezes, then goes dark; self-healing restarts the server,
             while the dark-camera alert still goes to a person.</p>`,
      try: { label: "Freeze the camera server", run: () => P.freezeCameraServer() },
      jd: "Physical security: cameras and video management" },
    { target: "panel-onboard", title: "Tooling for non-engineers: onboard a camera",
      body: `<p>Adding a camera used to be a 16-step runbook. Now it is one form. Before anything changes, the request is checked:</p>
             <ul><li>allowed characters only</li><li>streams only from the camera network (no server-side request forgery)</li>
             <li>no spreadsheet formula injection into the inventory</li></ul>
             <p>Then the platform waits until the camera is actually live, monitored and recording. On AWS: 10/10 onboarded, 50.5 s median.</p>`,
      try: { label: "Onboard parking_lot", run: () => P.onboardDemo() },
      jd: "Self-service tools for the security team" },
    { target: "role-chip", title: "Roles: who may do what",
      body: `<p>Sign-in issues a 15-minute signed token. Each role has an explicit permission list, and anything not
             listed is refused (deny by default):</p>
             <ul><li>viewer reads</li><li>operator also onboards cameras</li><li>admin also reads the audit log</li></ul>
             <p>Press the button to become a viewer, then try onboarding: it is refused, and the refusal is logged.
             A test suite sent 64 attack requests (forged, unsigned, expired and edited tokens, wrong roles); all 64 were rejected.</p>`,
      try: { label: "Switch to viewer", run: () => P.switchRole("viewer") },
      jd: "Security engineering: authentication, authorization, least privilege" },
    { target: "panel-audit", title: "A tamper-evident audit log",
      body: `<p>Every login, refusal and change is recorded. Each entry stores a SHA-256 hash of itself plus the previous
             entry's hash. Edit any old entry and the chain breaks at that point.</p>
             <p>Press the button to become admin, quietly edit an entry to hide a refusal, then press <b>Verify the chain</b>.
             Your browser recomputes every hash itself.</p>`,
      try: { label: "Become admin and tamper", run: async () => { P.switchRole("admin"); P.tamper(); } },
      jd: "Audit and compliance evidence" },
    { target: "panel-events", title: "The event pipeline",
      body: `<p>Camera detections arrive over MQTT and are normalized into one standard shape. Duplicates are dropped
             (all 9,000 test duplicates were caught), and the rest is stored.</p>
             <p>Under load (10,000 events at 200 per second), the database first took <b>710.7 ms</b> at the 95th percentile.
             Profiling found the cause, and tuning the write path brought it to <b>1.85 ms</b>, a 99.7% cut, with 100% of events delivered.</p>`,
      jd: "Reliable integrations between security systems" },
    { target: "panel-windows", title: "The Windows fleet",
      body: `<p>Three Windows Server 2022 servers, built from code and held to a 10-control CIS-based baseline by PowerShell DSC.</p>
             <ul><li><b>Drift:</b> when someone turned a firewall off, it was detected in 6.2 s (median) and fixed automatically.</li>
             <li><b>Patching:</b> Chocolatey patches roll out canary-first. A deliberately broken patch was stopped at the first
             server in 10 of 10 trials, then rolled back.</li></ul>`,
      jd: "Windows fleet automation; package and patch pipeline (Chocolatey)" },
    { target: "panel-pipeline", title: "CI/CD with automatic rollback",
      body: `<p>Every push runs the tests and checks the infrastructure code in GitHub Actions. A deploy:</p>
             <ul><li>signs in to AWS with a short-lived token (no stored keys)</li>
             <li>builds the new version next to the old one</li>
             <li>smoke-tests what the service does</li>
             <li>switches back automatically if the smoke test fails</li></ul>
             <p>On AWS, a release with a bug the unit tests missed was caught and rolled back in 5 of 5 runs, live for only 3.5 s.
             Press the button to replay one.</p>`,
      try: { label: "Deploy a broken release", run: () => P.deploy("bad") },
      jd: "CI/CD with rollback for infrastructure" },
    { target: "panel-results", title: "Every number has a source",
      body: `<p>Each result links to the benchmark output in the repository, including the raw data. Where something
             wasn't measured, the README says so rather than estimating.</p>
             <p>That's the tour. Everything stays interactive: click any device, switch roles, or break things again.</p>` },
  ];

  let i = 0, autoTimer = null, active = false;
  const layer = $("tour-layer"), spot = $("tour-spot"), card = $("tour-card");

  function place() {
    if (!active) return;
    const s = STEPS[i];
    const target = s.target && $(s.target);
    card.classList.toggle("center", !target);
    if (!target) {
      spot.classList.add("center");
      spot.style.cssText = "";
      card.style.left = `${Math.max(12, (innerWidth - card.offsetWidth) / 2)}px`;
      card.style.top = `${Math.max(12, (innerHeight - card.offsetHeight) / 2.4)}px`;
      return;
    }
    spot.classList.remove("center");
    const r = target.getBoundingClientRect();
    const pad = 6;
    Object.assign(spot.style, { left: `${r.left - pad}px`, top: `${r.top - pad}px`, width: `${r.width + pad * 2}px`, height: `${r.height + pad * 2}px` });
    // Card position, in order of preference: below, above, right, left of the highlight; else bottom-right corner.
    const cw = card.offsetWidth, ch = card.offsetHeight, gap = 14, m = 12;
    const clampTop = (t) => Math.min(Math.max(m, t), innerHeight - ch - m);
    const clampLeft = (l) => Math.min(Math.max(m, l), innerWidth - cw - m);
    let left, top;
    if (r.bottom + gap + ch <= innerHeight - m) { top = r.bottom + gap; left = clampLeft(r.left); }
    else if (r.top - gap - ch >= m) { top = r.top - gap - ch; left = clampLeft(r.left); }
    else if (r.right + gap + cw <= innerWidth - m) { left = r.right + gap; top = clampTop(r.top); }
    else if (r.left - gap - cw >= m) { left = r.left - gap - cw; top = clampTop(r.top); }
    else { left = innerWidth - cw - m; top = innerHeight - ch - m; }
    card.style.left = `${left}px`; card.style.top = `${top}px`;
  }

  async function show(n) {
    i = Math.max(0, Math.min(STEPS.length - 1, n));
    const s = STEPS[i];
    $("tour-progress").textContent = `Step ${i + 1} of ${STEPS.length}`;
    $("tour-title").textContent = s.title;
    $("tour-body").innerHTML = s.body;
    $("tour-jd").textContent = s.jd ? `Job requirement: ${s.jd}` : "";
    const tryBtn = $("tour-try");
    tryBtn.hidden = !(s.try && P.DEMO);
    if (s.try) tryBtn.textContent = s.try.label;
    $("tour-back").disabled = i === 0;
    $("tour-next").textContent = i === STEPS.length - 1 ? "Finish" : "Next";
    const target = s.target && $(s.target);
    if (target) {
      target.scrollIntoView({ behavior: matchMedia("(prefers-reduced-motion: reduce)").matches ? "auto" : "smooth", block: "center" });
      await new Promise((r) => setTimeout(r, 380));
    }
    place();
    scheduleAuto();
  }

  function scheduleAuto() {
    clearTimeout(autoTimer);
    if (!$("tour-auto").checked) return;
    const words = $("tour-body").textContent.split(/\s+/).length;
    autoTimer = setTimeout(async () => {
      const s = STEPS[i];
      if (s.try && P.DEMO) { await s.try.run(); await waitIdle(); await new Promise((r) => setTimeout(r, 1500)); }
      if (i < STEPS.length - 1) show(i + 1); else stop();
    }, Math.max(6000, words * 260));
  }

  // Panels grow while a replay runs (the timeline appears), so keep the highlight fitted to them.
  let follow = null;
  function start() { active = true; layer.hidden = false; follow = setInterval(place, 300); show(0); }
  function stop() { active = false; clearTimeout(autoTimer); clearInterval(follow); layer.hidden = true; }

  $("tour-btn").addEventListener("click", start);
  $("tour-next").addEventListener("click", () => (i === STEPS.length - 1 ? stop() : show(i + 1)));
  $("tour-back").addEventListener("click", () => show(i - 1));
  $("tour-skip").addEventListener("click", stop);
  $("tour-auto").addEventListener("change", scheduleAuto);
  $("tour-try").addEventListener("click", async () => {
    const s = STEPS[i];
    $("tour-try").disabled = true;
    await s.try.run();
    await waitIdle();
    $("tour-try").disabled = false;
    place();
  });
  addEventListener("resize", place);
  addEventListener("scroll", place, { passive: true });
  addEventListener("keydown", (e) => {
    if (!active) return;
    if (e.key === "ArrowRight") show(i + 1);
    else if (e.key === "ArrowLeft") show(i - 1);
    else if (e.key === "Escape") stop();
  });
  if (P.DEMO && !sessionStorage.getItem("toured")) { sessionStorage.setItem("toured", "1"); setTimeout(start, 600); }
})();
