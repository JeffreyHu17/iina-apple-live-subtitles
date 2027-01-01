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
let lastMessage = 0;
let mailbox = null;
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
    setTimeout(() => {
      if (name === "als-caption" && args[0] !== lastCaption) return;
      if (name === "als-clear" && lastCaption) return;
      rawRendererMessage(name, args);
    }, 120);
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
  rendererMessage("als-caption", [value, isFinal ? "1" : "0", setting("lines", 2, 1, 3)]);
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
    if (!helperPid && !helperStarting) {
      if (lastCaption) clearCaption();
      launchHelper();
    }
  } else if (!aheadControl && (helperPid || helperStarting || mailbox)) {
    // Pause releases the Core Audio tap and Speech task, but the renderer keeps
    // lastCaption frozen until playback resumes.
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
    if ((!enabled || (!aheadControl && !isPlaybackActive())) && helperPid) {
      utils.exec("/bin/kill", [String(helperPid)]).catch(() => {});
      return;
    }
    console.log(`Apple Live Subtitles ready: ${msg.locale || "ready"} (${msg.engine || "Apple Speech"})`);
    return;
  }

  if (msg.type === "chunk" && aheadControl) {
    chunks.set(msg.index, segmentWords(msg.words));
    updateTimeline();
    return;
  }
  if (msg.type === "fallback") {
    closeAhead();
    clearCaption();
    showStatus("预识别不可用，已切换到实时识别");
    if (!isPlaybackActive()) stopHelper();
    return;
  }
  if (msg.type === "caption") {
    if (!enabled || !isPlaybackActive()) return;
    captionMessagesReceived += 1;
    if (captionMessagesReceived <= 3) {
      console.log(`Live caption received #${captionMessagesReceived}: chars=${String(msg.text || "").length}, final=${!!msg.final}`);
    }
    liveCaption(msg);
    return;
  }

  if (msg.type === "error") {
    const message = msg.message || "helper error";
    console.error(`Live subtitle helper: ${message}`);
    stop();
    showStatus(message);
    return;
  }

  if (msg.type === "status") {
    const message = msg.message || "";
    console.log(`Live subtitle helper: ${message}`);
    if (msg.osd) showStatus(message);
  }
}

function readEvents() {
  if (!mailbox) return;
  const payload = file.read(mailbox, {});
  if (!payload) {
    if (Date.now() - lastMessage > (helperStarting ? 90000 : 30000)) {
      stop();
      showStatus("识别助手未响应，请重新开启字幕");
    }
    return;
  }
  lastMessage = Date.now();
  const generation = helperGeneration;
  file.write(mailbox, "");
  for (const line of payload.split("\n")) parseHelperLine(line, generation);
}

async function launchHelper() {
  if (!enabled || !isPlaybackActive() || helperStarting || helperPid) return;
  helperStarting = true;
  const generation = ++helperGeneration;
  helperPid = null;


  const helperApp = utils.resolvePath(HELPER_APP);
  if (!utils.fileInPath(helperApp)) {
    enabled = false;
    helperStarting = false;
    toggleItem.selected = false;
    menu.forceUpdate();
    showStatus("LiveSubtitleHelper.app is not installed. Run build.sh first.");
    return;
  }

  ensureRendererLoaded();
  const locale = String(pref("locale", "auto") || "auto");
  mailbox = "@tmp/als-events-" + Date.now() + "-" + Math.random().toString(36).slice(2);
  lastMessage = Date.now();
  try {
    file.write(mailbox, "");
    const aheadArgs = prepareAhead();
    const launch = await utils.exec(
      "/usr/bin/open",
      [
        "-n", "-g", helperApp, "--args",
        "--locale", locale,
        "--bundle-id", "com.colliderli.iina",
        "--mailbox", utils.resolvePath(mailbox), ...aheadArgs
      ]
    );

    if (launch.status !== 0) {
      throw new Error(`LaunchServices failed (${launch.status}): ${launch.stderr || launch.stdout || "unknown error"}`);
    }

  } catch (e) {
    if (generation !== helperGeneration) return;
    stop();
    showStatus(String(e));
  }
}

function stopHelper() {
  clearTimeout(seekTimer);
  resetLive();
  closeAhead();
  ++helperGeneration;
  helperPid = null;
  helperStarting = false;
  if (mailbox) {
    const path = utils.resolvePath(mailbox);
    mailbox = null;
    utils.exec("/bin/rm", ["-f", path]).catch(e => console.warn(String(e)));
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
  if (aheadControl) {
    previousPosition = -1;
    updateTimeline();
    return;
  }
  if (!isPlaybackActive()) {
    stopHelper();
    return;
  }
  stopHelper();
  seekTimer = setTimeout(launchHelper, 160);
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
menu.addItem(menu.item("导出已预识别的字幕（SRT）…", exportSubtitles));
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
    setTimeout(() => { if (enabled) { selectLiveSubtitleTrack(); syncRecognizerToPlayback(); } }, 140);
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

// Preferences are read on each new gesture or caption.
function setting(key, fallback, min, max) {
  const n = Number(pref(key, fallback));
  return Number.isFinite(n) ? Math.max(min, Math.min(max, n)) : fallback;
}

let held = null;
function releaseArrow(tap) {
  if (!held) return;
  const key = held;
  held = null;
  clearTimeout(key.timer);
  if (key.original !== null) {
    mpv.set("speed", key.original);
    console.log("Arrow restore " + key.original);
    if (tap) osd("恢复 " + key.original + "×");
  } else if (tap) {
    const seconds = key.direction * setting("skip", 5, 1, 120);
    mpv.command("seek", [String(seconds), "relative"]);
    osd((seconds > 0 ? "快进 " : "后退 ") + Math.abs(seconds) + " 秒");
  }
}

if (iina.input) {
  for (const direction of [-1, 1]) {
    const name = direction > 0 ? "RIGHT" : "LEFT";
    iina.input.onKeyDown(name, () => {
      if (core.status.idle || !pref("arrows", true)) return false;
      if (held && held.direction === direction) return true;
      if (held) releaseArrow(false);
      console.log("Arrow down " + name);
      const key = { direction, original: null };
      held = key;
      key.timer = setTimeout(() => {
        if (held !== key) return;
        const speed = Number(mpv.getNumber("speed"));
        if (!(speed > 0)) return;
        key.original = speed;
        const target = direction > 0 ? setting("fast", 3, 0.1, 16) : setting("slow", 0.5, 0.1, 16);
        mpv.set("speed", target);
        osd((direction > 0 ? "→ " : "← ") + target + "×");
        console.log("Arrow hold " + name + " speed=" + mpv.getNumber("speed"));
      }, setting("hold", 300, 100, 1500));
      return true;
    }, iina.input.PRIORITY_HIGH);
    iina.input.onKeyUp(name, () => {
      if (!held || held.direction !== direction) return false;
      console.log("Arrow up " + name);
      releaseArrow(true);
      return true;
    }, iina.input.PRIORITY_HIGH);
  }
  for (const name of ["iina.window-main.changed", "iina.window-will-close", "mpv.end-file", "mpv.shutdown"]) {
    event.on(name, () => releaseArrow(false));
  }
}

let aheadControl = null;
let chunks = new Map();
let liveTimer = null;
let hideTimer = null;
let seekTimer = null;
let pendingLive = null;
let previousPosition = -1;
let liveSerial = "";
let frozenPrefix = 0;

function mediaTime() {
  return Math.max(0, Number(mpv.getNumber("time-pos")) || 0);
}

function prepareAhead() {
  if (pref("mode", "auto") === "live") return [];
  try {
    const path = mpv.getString("path");
    const duration = Number(mpv.getNumber("duration"));
    const audio = (mpv.getNative("track-list") || []).find(t => t.type === "audio" && t.selected);
    if (!audio || audio.external) return [];
    const stream = audio["ff-index"];
    if (!path || !path.startsWith("/") || !(duration > 0) || !Number.isInteger(stream) ||
        stream < 0) return [];
    const control = "@tmp/als-" + Date.now() + "-" + Math.random().toString(36).slice(2);
    file.write(control, String(mediaTime()));
    const resolved = utils.resolvePath(control);
    if (!resolved) return [];
    aheadControl = control;
    previousPosition = -1;
    chunks.clear();
    const pace = setting("pace", 2, 0, 4);
    return ["--ahead", path, String(stream), resolved, String(duration), String(pace),
      pref("cache", true) ? "1" : "0", String(pref("locale", "auto"))];
  } catch (e) {
    console.warn("Using live recognition: " + e);
    return [];
  }
}

function closeAhead() {
  if (aheadControl) {
    const path = utils.resolvePath(aheadControl);
    utils.exec("/bin/rm", ["-f", path]).catch(e => console.warn(String(e)));
  }
  aheadControl = null;
  chunks.clear();
}

// Count full-width characters as two columns. Preserve spaces supplied by Speech.
function segmentWords(words) {
  const gap = setting("gap", 650, 200, 2000) / 1000;
  const limit = setting("length", 24, 8, 60) * 2;
  const lifetime = setting("linger", 2, 0.4, 6);
  const cues = [];
  let cue, width = 0;
  for (const word of words) {
    const size = Array.from(word.text).reduce((n, c) => n + (c.codePointAt(0) > 255 ? 2 : 1), 0);
    if (!cue || word.start - cue.end >= gap || word.start - cue.start >= 5 ||
        width + size > limit || /[。！？!?；;.]\s*$/.test(cue.text) ||
        (width >= limit * 0.55 && /[，,：:]\s*$/.test(cue.text))) {
      cue = { start: word.start, end: word.end, text: "" };
      cues.push(cue);
      width = 0;
    }
    cue.text += word.text;
    cue.end = word.end;
    width += size;
  }
  return cues.map((c, i) => ({
    start: c.start, text: c.text.trim(),
    end: Math.min(c.end + lifetime, cues[i+1] ? cues[i+1].start : Infinity)
  }));
}

function updateTimeline() {
  if (!enabled || !aheadControl || core.status.idle) return;
  const time = mediaTime();
  if (Math.floor(time) !== previousPosition) {
    file.write(aheadControl, String(time));
    previousPosition = Math.floor(time);
  }
  const clock = time - (Number(mpv.getNumber("sub-delay")) || 0);
  const index = Math.floor(clock / 6);
  const current = chunks.get(index) || [];
  const previous = chunks.get(index - 1) || [];
  const cue = current.concat(previous).find(c => c.start <= clock && clock < c.end);
  const text = cue ? cue.text : "";
  if (text !== lastCaption) renderCaption(text, true);
}
setInterval(() => { readEvents(); updateTimeline(); }, 120);
event.on("mpv.aid.changed", () => {
  if (!enabled || !aheadControl) return;
  clearCaption();
  stopHelper();
  seekTimer = setTimeout(launchHelper, 180);
});

function resetLive() {
  clearTimeout(liveTimer);
  clearTimeout(hideTimer);
  liveTimer = hideTimer = pendingLive = null;
  frozenPrefix = 0;
  liveSerial = "";
}

function liveCaption(msg) {
  if (liveSerial !== msg.serial) {
    frozenPrefix = 0;
    liveSerial = msg.serial;
  }
  const words = msg.words || [];
  const cues = segmentWords(words.slice(frozenPrefix));
  const latest = cues[cues.length - 1];
  const text = words.length ? (latest ? latest.text : "") : msg.text;
  if (!text) return;
  if (pendingLive && pendingLive.serial === msg.serial && pendingLive.text === text &&
      pendingLive.count === words.length) return;
  pendingLive = { text, final: !!msg.final, count: words.length, serial: msg.serial };
  clearTimeout(hideTimer);
  if (liveTimer !== null) return;
  liveTimer = setTimeout(() => {
    liveTimer = null;
    const item = pendingLive;
    if (!enabled || !item || aheadControl) return;
    if (item.text !== lastCaption) renderCaption(item.text, item.final);
    hideTimer = setTimeout(() => {
      if (!enabled || aheadControl || !isPlaybackActive()) return;
      if (liveSerial === item.serial) frozenPrefix = item.count;
      clearCaption();
    }, setting("linger", 2, 0.4, 6) * 1000);
  }, setting("stability", 130, 0, 500));
}

function srtTime(seconds) {
  const ms = Math.round(seconds * 1000);
  const pad = n => String(n).padStart(2, "0");
  return pad(Math.floor(ms / 3600000)) + ":" + pad(Math.floor(ms / 60000) % 60) +
    ":" + pad(Math.floor(ms / 1000) % 60) + "," + String(ms % 1000).padStart(3, "0");
}

function exportSubtitles() {
  const cues = [];
  for (const group of chunks.values()) cues.push(...group);
  cues.sort((a, b) => a.start - b.start);
  if (!cues.length) return showStatus("当前还没有可导出的预识别字幕");
  const data = cues.map((cue, i) => {
    const end = i + 1 < cues.length ? Math.min(cue.end, cues[i+1].start) : cue.end;
    return [i + 1, srtTime(cue.start) + " --> " + srtTime(end), cue.text, ""].join("\n");
  }).join("\n");
  const path = "@data/subtitles-" + Date.now() + ".srt";
  file.write(path, data);
  utils.exec("/usr/bin/open", ["-R", utils.resolvePath(path)]).catch(e => showStatus(String(e)));
}
