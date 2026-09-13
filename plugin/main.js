const { core, event, menu, utils, preferences, console, mpv, file } = iina;

const HELPER_APP = "~/Library/Application Support/iina-apple-live-subtitles/LiveSubtitleHelper.app";
const HELPER_LOG = "~/Library/Logs/IINAAppleLiveSubtitles/helper.log";
const RENDERER_SCRIPT = "~/Library/Application Support/iina-apple-live-subtitles/iina_apple_live_subtitles_renderer.lua";
const RENDERER_SCRIPT_NAME = "iina_apple_live_subtitles_renderer";
const LIVE_TRACK_TITLE = "Apple Live Subtitles";
const LIVE_TRACK_FILE = "@tmp/apple-live-subtitles-control.srt";
const AUTO_MAX_VISIBLE_CHARS = 180;

let enabled = false;
let helperPid = null;
let helperGeneration = 0;
let stdoutBuffer = "";
let activeFIFO = null;
let lastCaption = "";
let lastFinal = true;
let liveTrackId = null;
let previousSubtitleId = null;
let suppressSubtitleReaction = false;
let pendingSelectLiveTrack = false;
let helperStarting = false;
let captionMessagesReceived = 0;
let rendererLoaded = false;
let rendererLoadAttempted = false;

function pref(key, fallback) {
  const value = preferences.get(key);
  return value === undefined || value === null ? fallback : value;
}

function osd(message) {
  try { core.osd(message); } catch (_) {}
}

function showStatus(text) {
  if (text) osd(`Live Subtitles: ${text}`);
}

function localeForTrack() {
  const locale = String(pref("locale", "auto") || "auto");
  if (locale === "auto") return "und";
  return locale.replace("_", "-");
}

function syncLiveTrackId() {
  try {
    const track = core.subtitle.tracks.find((t) =>
      t && (t.title === LIVE_TRACK_TITLE || t.formattedTitle === LIVE_TRACK_TITLE)
    );
    liveTrackId = track ? Number(track.id) : null;
  } catch (_) {
    liveTrackId = null;
  }
  return liveTrackId;
}

function ensureLiveSubtitleTrack() {
  if (!Boolean(pref("subtitleTrackIntegration", true)) || core.status.idle) return null;
  if (syncLiveTrackId() !== null) return liveTrackId;

  // This tiny invisible SRT is only a control track so Apple Live Subtitles
  // appears in IINA's native Subtitle Track selector. Live text is rendered by
  // a persistent mpv ASS OSD overlay, not by reloading this SRT.
  try {
    file.write(LIVE_TRACK_FILE, "1\n00:00:00,000 --> 23:59:59,000\n\u2060\n");
    const path = utils.resolvePath(LIVE_TRACK_FILE);
    mpv.command("sub-add", [path, "auto", LIVE_TRACK_TITLE, localeForTrack()]);
    syncLiveTrackId();
  } catch (e) {
    console.warn(`Unable to add native live-subtitle selector track: ${e}`);
  }
  return liveTrackId;
}

function selectLiveSubtitleTrack() {
  if (!Boolean(pref("subtitleTrackIntegration", true))) return;
  pendingSelectLiveTrack = true;
  const before = core.subtitle.id;
  ensureLiveSubtitleTrack();

  const selectNow = () => {
    if (!pendingSelectLiveTrack || !enabled) return;
    syncLiveTrackId();
    if (liveTrackId === null) return;
    if (Number(core.subtitle.id) !== liveTrackId) {
      previousSubtitleId = before === undefined ? null : before;
      suppressSubtitleReaction = true;
      try { core.subtitle.id = liveTrackId; } catch (_) { mpv.set("sid", liveTrackId); }
      setTimeout(() => { suppressSubtitleReaction = false; }, 50);
    }
    pendingSelectLiveTrack = false;
  };

  selectNow();
  if (pendingSelectLiveTrack) setTimeout(selectNow, 120);
}

function restorePreviousSubtitleTrack() {
  pendingSelectLiveTrack = false;
  syncLiveTrackId();
  if (liveTrackId === null || Number(core.subtitle.id) !== liveTrackId) {
    previousSubtitleId = null;
    return;
  }

  suppressSubtitleReaction = true;
  try {
    if (previousSubtitleId === null || previousSubtitleId === undefined) {
      mpv.set("sid", "no");
    } else {
      core.subtitle.id = Number(previousSubtitleId);
    }
  } catch (_) {}
  previousSubtitleId = null;
  setTimeout(() => { suppressSubtitleReaction = false; }, 50);
}

function ensureRendererLoaded() {
  if (rendererLoaded) return true;
  const rendererPath = utils.resolvePath(RENDERER_SCRIPT);
  if (!utils.fileInPath(rendererPath)) {
    if (!rendererLoadAttempted) {
      rendererLoadAttempted = true;
      console.error(`Live subtitle renderer is missing: ${rendererPath}`);
      showStatus("ASS renderer is not installed. Run build.sh again.");
    }
    return false;
  }

  try {
    mpv.command("load-script", [rendererPath]);
    rendererLoaded = true;
    rendererLoadAttempted = true;
    console.log("Loaded mpv/libass live subtitle renderer.");
    return true;
  } catch (e) {
    rendererLoadAttempted = true;
    console.error(`Unable to load ASS renderer: ${e}`);
    return false;
  }
}

function rawRendererMessage(name, args = []) {
  try {
    mpv.command("script-message-to", [RENDERER_SCRIPT_NAME, name, ...args.map(String)]);
    return true;
  } catch (e) {
    console.warn(`Unable to send ${name} to ASS renderer: ${e}`);
    return false;
  }
}

function rendererMessage(name, args = []) {
  const wasLoaded = rendererLoaded;
  if (!ensureRendererLoaded()) return false;
  rawRendererMessage(name, args);
  // load-script initialization timing has changed across mpv versions. A
  // single delayed duplicate makes the first caption reliable without adding
  // polling, files or a persistent queue. Replacing the same overlay is cheap.
  if (!wasLoaded) {
    setTimeout(() => rawRendererMessage(name, args), 120);
  }
  return true;
}

function tailText(text) {
  const maxChars = AUTO_MAX_VISIBLE_CHARS;
  if (!text || text.length <= maxChars) return text || "";
  let tail = text.slice(-maxChars);
  const cut = tail.search(/[\s，。！？,.!?;；:：]/);
  if (cut >= 0 && cut < 30) tail = tail.slice(cut + 1);
  return tail.trim();
}

function renderCaption(text, isFinal) {
  const value = tailText(text);
  lastCaption = value;
  lastFinal = !!isFinal;
  if (!value) {
    rendererMessage("als-clear");
    return;
  }
  rendererMessage("als-caption", [value, isFinal ? "1" : "0"]);
}

function clearCaption() {
  lastCaption = "";
  lastFinal = true;
  rendererMessage("als-clear");
}

function isPlaybackActive() {
  if (core.status.idle) return false;
  try {
    if (mpv.getFlag("pause")) return false;
    if (mpv.getFlag("eof-reached")) return false;
    return true;
  } catch (_) {
    return !Boolean(core.status.paused);
  }
}

function syncRecognizerToPlayback() {
  if (!enabled) return;
  if (isPlaybackActive()) {
    if (!helperPid && !helperStarting) launchHelper();
  } else if (helperPid || helperStarting || activeFIFO) {
    // Pause releases the Core Audio tap and Speech task, but the renderer keeps
    // lastCaption frozen until new speech arrives after playback resumes.
    stopHelper();
  }
}

function parseHelperLine(line, generation) {
  line = line.trim();
  if (!line || generation !== helperGeneration) return;
  let msg;
  try { msg = JSON.parse(line); }
  catch (e) {
    console.warn(`Helper emitted non-JSON output: ${line}`);
    return;
  }

  if (msg.type === "pid") {
    helperPid = Number(msg.pid);
    return;
  }

  if (msg.type === "ready") {
    helperPid = Number(msg.pid);
    helperStarting = false;
    if ((!enabled || !isPlaybackActive()) && helperPid) {
      utils.exec("/bin/kill", [String(helperPid)]).catch(() => {});
      return;
    }
    console.log(`Apple Live Subtitles ready: ${msg.locale || "ready"} (${msg.engine || "Apple Speech"})`);
    return;
  }

  if (msg.type === "caption") {
    if (!enabled || !isPlaybackActive()) return;
    captionMessagesReceived += 1;
    if (captionMessagesReceived <= 3) {
      console.log(`Live caption received #${captionMessagesReceived}: chars=${String(msg.text || "").length}, final=${!!msg.final}`);
    }
    renderCaption(msg.text || "", !!msg.final);
    return;
  }

  if (msg.type === "error") {
    const message = msg.message || "helper error";
    console.error(`Live subtitle helper: ${message}`);
    showStatus(message);
    return;
  }

  if (msg.type === "status") {
    const message = msg.message || "";
    console.log(`Live subtitle helper: ${message}`);
    if (msg.osd) showStatus(message);
  }
}

function handleStdout(data, generation) {
  if (generation !== helperGeneration) return;
  stdoutBuffer += data;
  const lines = stdoutBuffer.split("\n");
  stdoutBuffer = lines.pop() || "";
  for (const line of lines) parseHelperLine(line, generation);
}

async function launchHelper() {
  if (!enabled || !isPlaybackActive() || helperStarting || helperPid) return;
  helperStarting = true;
  const generation = ++helperGeneration;
  helperPid = null;
  stdoutBuffer = "";

  const helperApp = utils.resolvePath(HELPER_APP);
  if (!utils.fileInPath(helperApp)) {
    enabled = false;
    toggleItem.selected = false;
    menu.forceUpdate();
    showStatus("LiveSubtitleHelper.app is not installed. Run build.sh first.");
    return;
  }

  ensureRendererLoaded();
  const locale = String(pref("locale", "auto") || "auto");
  const fifo = `/tmp/iina-apple-live-subtitles-${Date.now()}-${Math.floor(Math.random() * 1000000)}.fifo`;
  activeFIFO = fifo;
  showStatus("Starting Apple Live Subtitles…");

  try {
    await utils.exec("/usr/bin/mkfifo", [fifo]);

    const readerPromise = utils.exec(
      "/bin/cat",
      [fifo],
      undefined,
      (chunk) => handleStdout(chunk, generation),
      (chunk) => console.warn(`Live subtitle FIFO reader stderr: ${chunk}`)
    );

    const launch = await utils.exec(
      "/usr/bin/open",
      [
        "-n", "-g", helperApp, "--args",
        "--locale", locale,
        "--bundle-id", "com.colliderli.iina",
        "--output-fifo", fifo
      ]
    );

    if (launch.status !== 0) {
      throw new Error(`LaunchServices failed (${launch.status}): ${launch.stderr || launch.stdout || "unknown error"}`);
    }

    const readerResult = await readerPromise;
    if (generation !== helperGeneration) return;
    helperPid = null;
    helperStarting = false;

    if (enabled) {
      const suffix = readerResult.status === 0 ? "" : ` (reader ${readerResult.status})`;
      const message = `Helper exited unexpectedly${suffix}. Check helper.log.`;
      console.error(message);
      showStatus(message);
      enabled = false;
      toggleItem.selected = false;
      restorePreviousSubtitleTrack();
      menu.forceUpdate();
    }
  } catch (e) {
    if (generation !== helperGeneration) return;
    helperPid = null;
    helperStarting = false;
    enabled = false;
    toggleItem.selected = false;
    restorePreviousSubtitleTrack();
    menu.forceUpdate();
    showStatus(`failed: ${e}`);
  } finally {
    if (generation === helperGeneration) helperStarting = false;
    if (activeFIFO === fifo) activeFIFO = null;
    try { await utils.exec("/bin/rm", ["-f", fifo]); } catch (_) {}
  }
}

async function stopHelper() {
  const pid = helperPid;
  const fifo = activeFIFO;
  ++helperGeneration;
  helperPid = null;
  helperStarting = false;
  stdoutBuffer = "";
  activeFIFO = null;
  if (pid) {
    try { await utils.exec("/bin/kill", [String(pid)]); } catch (_) {}
  }
  if (fifo) {
    try { await utils.exec("/bin/rm", ["-f", fifo]); } catch (_) {}
  }
}

function start(selectTrack = true) {
  if (enabled) {
    if (selectTrack) selectLiveSubtitleTrack();
    syncRecognizerToPlayback();
    return;
  }
  enabled = true;
  captionMessagesReceived = 0;
  toggleItem.selected = true;
  menu.forceUpdate();
  ensureRendererLoaded();
  clearCaption();
  if (selectTrack) selectLiveSubtitleTrack();
  if (isPlaybackActive()) {
    launchHelper();
  } else {
    console.log("Apple Live Subtitles armed; recognition will start when playback resumes.");
  }
}

function stop(restoreTrack = true) {
  if (!enabled && !helperPid) return;
  enabled = false;
  toggleItem.selected = false;
  menu.forceUpdate();
  clearCaption();
  stopHelper();
  if (restoreTrack) restorePreviousSubtitleTrack();
}

function restartAfterSeek() {
  if (!enabled) return;
  clearCaption();
  if (!isPlaybackActive()) {
    stopHelper();
    return;
  }
  stopHelper().then(() => {
    if (enabled && isPlaybackActive()) setTimeout(launchHelper, 120);
  });
}

function openHelperLog() {
  const path = utils.resolvePath(HELPER_LOG);
  utils.exec("/usr/bin/open", [path]).catch((e) => {
    osd(`Could not open helper log: ${e}`);
  });
}

function openPrivacySettings() {
  utils.exec("/usr/bin/open", ["x-apple.systempreferences:com.apple.preference.security"]).catch((e) => {
    osd(`Could not open System Settings: ${e}`);
  });
}

const toggleItem = menu.item("Apple Live Subtitles", () => {
  if (enabled) stop(); else start();
}, { selected: false, keyBinding: "Meta+Shift+L" });

menu.addItem(toggleItem);
menu.addItem(menu.item("Clear Live Subtitle", clearCaption));
menu.addItem(menu.item("Open Helper Log…", openHelperLog));
menu.addItem(menu.item("Open Privacy Settings…", openPrivacySettings));

event.on("iina.window-loaded", () => {
  ensureRendererLoaded();
  if (Boolean(pref("autoStart", false)) && !core.status.idle) start();
});

event.on("iina.file-loaded", () => {
  liveTrackId = null;
  previousSubtitleId = null;
  clearCaption();
  ensureRendererLoaded();
  if (Boolean(pref("subtitleTrackIntegration", true))) {
    setTimeout(ensureLiveSubtitleTrack, 80);
  }
  if (Boolean(pref("autoStart", false)) && !enabled) {
    setTimeout(() => start(true), 140);
  } else if (enabled) {
    setTimeout(selectLiveSubtitleTrack, 140);
  }
});

event.on("mpv.track-list.changed", () => {
  syncLiveTrackId();
});

event.on("mpv.sid.changed", () => {
  if (suppressSubtitleReaction || !Boolean(pref("subtitleTrackIntegration", true))) return;
  syncLiveTrackId();
  const current = core.subtitle.id === null || core.subtitle.id === undefined ? null : Number(core.subtitle.id);
  if (liveTrackId !== null && current === liveTrackId) {
    if (!enabled) start(false);
  } else if (enabled) {
    stop(false);
    previousSubtitleId = null;
  }
});

event.on("mpv.pause.changed", () => {
  if (!enabled) return;
  syncRecognizerToPlayback();
});

event.on("mpv.seek", restartAfterSeek);
event.on("mpv.end-file", () => {
  clearCaption();
  stopHelper();
});
event.on("mpv.shutdown", () => {
  stopHelper();
  rawRendererMessage("als-remove");
});
