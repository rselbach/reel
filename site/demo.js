(() => {
  function init() {
  const consoleEl = document.querySelector(".console");
  const toggleBtn = document.getElementById("demo-toggle");
  const toggleVerb = document.getElementById("demo-toggle-verb");
  const playIcon = toggleBtn ? toggleBtn.querySelector(".icon-play") : null;
  const pauseIcon = toggleBtn ? toggleBtn.querySelector(".icon-pause") : null;

  const stageMode = document.getElementById("stage-mode");
  const stageClock = document.getElementById("stage-clock");
  const timeline = document.getElementById("stage-timeline");
  const hintKeys = document.getElementById("demo-hint-keys");
  const statusEl = document.getElementById("demo-status");

  const captureClock = document.getElementById("capture-clock");
  const captureClick = document.getElementById("capture-click");
  const micMeter = document.getElementById("mic-meter");
  const editViewport = document.getElementById("edit-viewport");
  const editKeys = document.getElementById("edit-keys");
  const exportList = document.getElementById("export-list");
  const exportFill = document.getElementById("export-fill");
  const exportPath = document.getElementById("export-path");
  const exportDoneLabel = document.getElementById("export-done-label");

  if (!consoleEl || !toggleBtn) return;

  const tabs = Array.from(consoleEl.querySelectorAll(".tabs button[data-tab]"));
  const panes = Array.from(consoleEl.querySelectorAll(".workspace [data-pane]"));
  const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)");

  const tabMeta = {
    capture: {
      mode: "REC",
      clock: "0:06.2 / 0:18.4",
      playhead: "31",
      keys: "⇧⌘R start/stop · ⇧⌘P pause · ⌥⇧⌘R discard",
      status: "Window framed on Charcoal backdrop",
    },
    edit: {
      mode: "EDIT",
      clock: "0:12.4 / 0:15.2",
      playhead: "69",
      keys: "I/O trim · ⌘B split · Z zoom · J/K/L shuttle",
      status: "3.2s pause cut · 180% zoom aimed at Publish demo",
    },
    deliver: {
      mode: "EXPORT",
      clock: "0:15.2 edited",
      playhead: "100",
      keys: "MP4 · 1080p/720p copy · 800 px GIF · Copy & drag",
      status: "Exported and copied to clipboard",
    },
  };

  const walkthroughSteps = [
    {
      tab: "capture",
      mode: "REC",
      clock: "0:02.4 / 0:18.4",
      captureClock: "0:02",
      playhead: "14",
      meter: 3,
      pulseClick: false,
      status: "Recording Greendale Alpine Club window at 60 fps",
    },
    {
      tab: "capture",
      mode: "REC",
      clock: "0:05.8 / 0:18.4",
      captureClock: "0:05",
      playhead: "31",
      meter: 5,
      pulseClick: true,
      status: "Click highlighted on Publish demo · Mic + System active",
    },
    {
      tab: "capture",
      mode: "PAUSED",
      clock: "0:06.0 / 0:18.4",
      captureClock: "0:06",
      playhead: "42",
      meter: 1,
      pulseClick: false,
      status: "Paused with ⇧⌘P — dead air stays out of the take",
    },
    {
      tab: "edit",
      mode: "EDIT",
      clock: "0:06.0 / 0:18.4",
      playhead: "34",
      editStep: "split",
      zoomed: false,
      status: "Split at 0:06.0 with ⌘B to isolate the pause",
    },
    {
      tab: "edit",
      mode: "EDIT",
      clock: "0:06.0 / 0:15.2",
      playhead: "51",
      editStep: "delete",
      zoomed: false,
      status: "Removed 3.2s wait — click the hatched clip anytime to restore",
    },
    {
      tab: "edit",
      mode: "EDIT",
      clock: "0:12.4 / 0:15.2",
      playhead: "71",
      editStep: "zoom",
      zoomed: true,
      status: "Added 180% zoom scene with Z, focused on Publish demo",
    },
    {
      tab: "deliver",
      mode: "EXPORT",
      clock: "0:15.2 edited",
      playhead: "86",
      preset: "720p",
      progress: "64",
      path: "~/Movies/Reel/Greendale tour-720p.mp4",
      doneLabel: "Encoding 720p copy… 64%",
      status: "Exporting smaller 720p copy for pull request",
    },
    {
      tab: "deliver",
      mode: "READY",
      clock: "0:15.2 edited",
      playhead: "100",
      preset: "mp4",
      progress: "100",
      path: "~/Movies/Reel/Greendale tour.mp4",
      doneLabel: "Copied to clipboard",
      status: "Done — paste straight into an issue or drag out of preview",
    },
  ];

  let activeTab = "capture";
  let timerId = null;
  let stepIndex = 0;

  function setMeter(level) {
    if (!micMeter) return;
    const bars = micMeter.querySelectorAll("i");
    bars.forEach((bar, index) => {
      bar.classList.toggle("on", index < level);
    });
  }

  function setEditKey(stepName) {
    if (!editKeys) return;
    editKeys.querySelectorAll(".key-chip").forEach((chip) => {
      chip.classList.toggle("is-active", chip.dataset.step === stepName);
    });
  }

  function setExportPreset(presetName) {
    if (!exportList) return;
    exportList.querySelectorAll(".export-row").forEach((row) => {
      row.classList.toggle("is-active", row.dataset.preset === presetName);
    });
  }

  function setPlayingUi(isPlaying) {
    if (playIcon) playIcon.hidden = isPlaying;
    if (pauseIcon) pauseIcon.hidden = !isPlaying;
    if (toggleVerb) {
      if (isPlaying) {
        toggleVerb.textContent = "Pause";
      } else {
        toggleVerb.textContent = reducedMotion.matches ? "Next" : "Play";
      }
    }
    toggleBtn.setAttribute("aria-pressed", String(isPlaying));
  }

  function applyTabDefaults(name) {
    activeTab = name;
    consoleEl.dataset.active = name;

    tabs.forEach((btn) => {
      btn.setAttribute("aria-pressed", String(btn.dataset.tab === name));
    });
    panes.forEach((pane) => {
      pane.hidden = pane.dataset.pane !== name;
    });

    const meta = tabMeta[name];
    if (!meta) return;

    if (stageMode) stageMode.textContent = meta.mode;
    if (stageClock) stageClock.textContent = meta.clock;
    if (timeline) timeline.dataset.playhead = meta.playhead;
    if (hintKeys) hintKeys.textContent = meta.keys;
    if (statusEl) statusEl.textContent = meta.status;

    if (name === "capture") {
      if (captureClock) captureClock.textContent = "0:06";
      if (captureClick) captureClick.classList.remove("is-pulsing");
      setMeter(3);
    } else if (name === "edit") {
      setEditKey("zoom");
      if (editViewport) editViewport.classList.add("is-zoomed");
    } else if (name === "deliver") {
      setExportPreset("mp4");
      if (exportFill) exportFill.dataset.progress = "100";
      if (exportPath) exportPath.textContent = "~/Movies/Reel/Greendale tour.mp4";
      if (exportDoneLabel) exportDoneLabel.textContent = "Copied to clipboard";
    }
  }

  function applyStep(step) {
    if (activeTab !== step.tab) {
      applyTabDefaults(step.tab);
    }
    if (stageMode) stageMode.textContent = step.mode;
    if (stageClock) stageClock.textContent = step.clock;
    if (timeline) timeline.dataset.playhead = step.playhead;
    if (statusEl) statusEl.textContent = step.status;

    if (step.tab === "capture") {
      if (captureClock && step.captureClock) {
        captureClock.textContent = step.captureClock;
      }
      if (captureClick) {
        captureClick.classList.toggle("is-pulsing", Boolean(step.pulseClick));
      }
      if (typeof step.meter === "number") setMeter(step.meter);
    } else if (step.tab === "edit") {
      if (step.editStep) setEditKey(step.editStep);
      if (editViewport) {
        editViewport.classList.toggle("is-zoomed", Boolean(step.zoomed));
      }
    } else if (step.tab === "deliver") {
      if (step.preset) setExportPreset(step.preset);
      if (exportFill && step.progress) exportFill.dataset.progress = step.progress;
      if (exportPath && step.path) exportPath.textContent = step.path;
      if (exportDoneLabel && step.doneLabel) {
        exportDoneLabel.textContent = step.doneLabel;
      }
    }
  }

  function stopWalkthrough() {
    if (timerId !== null) {
      window.clearInterval(timerId);
      timerId = null;
    }
    setPlayingUi(false);
  }

  function startWalkthrough() {
    stopWalkthrough();

    if (reducedMotion.matches) {
      stepIndex = (stepIndex + 1) % walkthroughSteps.length;
      applyStep(walkthroughSteps[stepIndex]);
      return;
    }

    stepIndex = 0;
    applyStep(walkthroughSteps[stepIndex]);
    setPlayingUi(true);

    timerId = window.setInterval(() => {
      stepIndex += 1;
      if (stepIndex >= walkthroughSteps.length) {
        stopWalkthrough();
        return;
      }
      applyStep(walkthroughSteps[stepIndex]);
    }, 1500);
  }

  tabs.forEach((btn) => {
    btn.addEventListener("click", () => {
      stopWalkthrough();
      applyTabDefaults(btn.dataset.tab);
    });
  });

  toggleBtn.addEventListener("click", () => {
    if (timerId !== null) {
      stopWalkthrough();
    } else {
      startWalkthrough();
    }
  });

  document.addEventListener("keydown", (event) => {
    if (event.key === "Escape" && timerId !== null) {
      stopWalkthrough();
      applyTabDefaults(activeTab);
    }
  });

  toggleBtn.hidden = false;
  setPlayingUi(false);
  applyTabDefaults("capture");
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init, { once: true });
  } else {
    init();
  }
})();
