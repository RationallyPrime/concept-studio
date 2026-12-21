// Frontend for the MMH3 cockpit: per-shot prompt boxes, run-number gating, reroll, suffix picker, saved speed presets,
// readouts, node status lines and the finished-queue notification.
import { app } from "../../scripts/app.js";
import { api } from "../../scripts/api.js";

const state = { rerolling: false, runs: new Map() };
const STATUS_TYPES = new Set([
  "MMH3Run", "MMH3GenerateTakes", "MMH3EnhanceTakes", "MMH3AssembleScene", "MMH3AnchorStrip",
  "MMH3GenerateReferenceTakes", "MMH3EnhanceReferenceTakes", "MMH3Notify",
]);

const widget = (node, name) => node?.widgets?.find((w) => w.name === name);
const graphNodes = () => app.graph?._nodes ?? app.graph?.nodes ?? [];
const nodesOfType = (type) => graphNodes().filter((n) => n.type === type || n.comfyClass === type);
const alignFrames = (n) => { while (n % 17 !== 5) n += 1; return n; };
const secondsToFrames = (s) => alignFrames(Math.max(5, Math.round(s * 24)));
// Mirrors canvas.grid_canvas and cockpit.ASPECT_RATIOS: a shape's nominal canvas gives the ratio, megapixels the area.
const ASPECT_RATIOS = {
  "9:16": [864, 1536], "16:9": [1536, 864], "1:1": [1024, 1024], "4:3": [1152, 864], "3:4": [864, 1152],
  "21:9": [1536, 640], "≈720p": [1280, 704],
};
const roundGrid = (value) => Math.max(32, Math.floor(value / 32 + 0.5) * 32);
function shapeSize([width, height], megapixels) {
  const long = Math.max(width, height);
  const short = Math.min(width, height);
  const longSide = roundGrid(Math.sqrt((Number(megapixels) || 0.5) * 1e6 * long / short));
  const shortSide = roundGrid(longSide * short / long);
  return width >= height ? [longSide, shortSide] : [shortSide, longSide];
}
// In a one take every prompt box is a beat of one shot; otherwise each box is its own shot.
const oneTake = () => nodesOfType("MMH3LongTake").some((n) => n.mode === 0 && widget(n, "continuity")?.value === "one take");
// shot_count is on Long take. Bypassed or missing, the backend makes every box up to the last one with text, so the
// editor shows those and one empty box after them.
const activeLongTake = () => nodesOfType("MMH3LongTake").find((n) => n.mode === 0);
const boxNoun = () => (oneTake() ? "Beat" : "Shot");

function hideWidget(w) {
  if (!w) return;
  w.hidden = true;
  w.computeSize = () => [0, -4];
  if (w.element) w.element.style.display = "none";
}

// A widget whose value another node owns while a socket is linked: folded away while it is, back when it is not.
function setFolded(node, names, folded) {
  for (const name of names) {
    const w = widget(node, name);
    if (!w || Boolean(w.mmh3Folded) === folded) continue;
    if (folded) {
      w.mmh3Folded = { computeSize: w.computeSize, hidden: w.hidden };
      w.hidden = true;
      w.computeSize = () => [0, -4];
    } else {
      w.computeSize = w.mmh3Folded.computeSize;
      w.hidden = w.mmh3Folded.hidden;
      delete w.mmh3Folded;
    }
    if (w.element) w.element.style.display = folded ? "none" : "";
  }
}

const linked = (node, name) => node.inputs?.some((input) => input.name === name && input.link != null);

function grow(node) {
  const size = node.computeSize();
  node.setSize([Math.max(node.size[0], size[0]), Math.max(size[1], 40)]);
  app.graph?.setDirtyCanvas(true, true);
}

function addTextBlock(node, name, className) {
  const element = document.createElement("div");
  element.className = className;
  Object.assign(element.style, {
    font: "12px var(--font-mono, monospace)", whiteSpace: "pre-wrap", overflow: "auto",
    color: "var(--descrip-text, #aaa)", padding: "4px 6px", boxSizing: "border-box",
  });
  const w = node.addDOMWidget(name, name, element, { serialize: false, getMinHeight: () => 24 });
  w.serialize = false;
  return { w, element };
}

// Run folder -------------------------------------------------------------------------------------------------

// Mirrors run_base in runs.py.
function runBase(node) {
  const name = widget(node, "run_name")?.value ?? "";
  const [project, scene, shot] = ["project", "scene", "shot"].map((key) => (widget(node, key)?.value ?? "").trim());
  if (!project && !scene && !shot) return `MMH3_sequences/${name}`;
  return `production/projects/${project}/scenes/${scene}/shots/${shot}/runs/${name}`;
}

function runFolder(node) {
  const base = runBase(node);
  const number = widget(node, "run_number")?.value ?? 0;
  const draft = widget(node, "draft")?.value ?? false;
  const name = number ? `${base}_${String(number).padStart(3, "0")}` : base;
  return draft ? `${name}_draft` : name;
}

const currentRun = () => {
  const run = nodesOfType("MMH3Run")[0];
  return run ? runFolder(run) : null;
};

async function fetchRun(name, fresh = false) {
  if (!name) return null;
  const cached = state.runs.get(name);
  if (!fresh && cached && Date.now() - cached.at < 4000) return cached.data;
  try {
    const response = await api.fetchApi(`/mmh3/run?name=${encodeURIComponent(name)}`);
    const data = response.ok ? await response.json() : null;
    state.runs.set(name, { at: Date.now(), data });
    return data;
  } catch {
    return null;
  }
}

function generatesThisQueue() {
  return nodesOfType("MMH3GenerateTakes").some((n) => n.mode === 0);
}

function setupRun(node) {
  const number = widget(node, "run_number");
  const index = node.widgets.indexOf(number);
  const control = node.widgets.find((w, i) => i > index && w.options?.values?.includes?.("increment"));
  for (const hook of ["beforeQueued", "afterQueued"]) {
    const original = control?.[hook];
    if (typeof original !== "function") continue;
    // A new take only when this queue generates, and never for a reroll of the last shot.
    control[hook] = function (...args) {
      if (state.rerolling || !generatesThisQueue()) return;
      return original.apply(this, args);
    };
  }
  const { element } = addTextBlock(node, "mmh3_folder", "mmh3-folder");
  const refresh = async () => {
    const name = runFolder(node);
    const data = await fetchRun(name);
    const saved = data?.exists ? Object.keys(data.clips).length : 0;
    element.textContent = `→ ${name}` + (saved ? ` · ${saved} takes saved` : " · empty");
  };
  node.mmh3Timer = setInterval(refresh, 2000);
  refresh();
}

// Shot prompts -----------------------------------------------------------------------------------------------

// The shared text fields of Shot prompts, in the order prompt files list them.
const PROMPT_SET_KEYS = ["style", "soundscape", "music", "reference_sections", "negative"];

function parsePromptFile(text) {
  const result = { style: "", soundscape: "", music: "", reference_sections: "", negative: "", shots: [] };
  const header = /^===\s*(style|soundscape|music|reference_sections|negative(?:\s+\d+)?|encoded\s+shot\s+\d+|(?:shot|clip)\s+(\d+)([^=]*?))\s*===\s*$/gim;
  const negatives = {};
  const marks = [...text.matchAll(header)];
  if (!marks.length) {
    // H3Forge prompt files: one line, shots separated by " | ".
    result.shots = text.split("|").map((t) => ({ text: t.trim(), seed_offset: 0, seconds: 0 })).filter((c) => c.text);
    return result;
  }
  marks.forEach((mark, i) => {
    const body = text.slice(mark.index + mark[0].length, marks[i + 1]?.index ?? text.length).trim();
    const kind = mark[1].toLowerCase();
    // Encoded shots are the writer's output for reference shots, not prompts to edit.
    if (/^encoded\s+shot/.test(kind)) return;
    // "negative 3" is shot 3's own negative; a bare "negative" is the shared one.
    const own = kind.match(/^negative\s+(\d+)$/);
    if (own) { negatives[Number(own[1]) - 1] = body; return; }
    if (!/^(?:shot|clip)/.test(kind)) { result[kind] = body; return; }
    const extra = mark[3] ?? "";
    const seed = extra.match(/seed\s*([+-]?\d+)/i);
    const seconds = extra.match(/([\d.]+)\s*s\b/i);
    result.shots[Number(mark[2]) - 1] = {
      text: body, seed_offset: seed ? Number(seed[1]) : 0, seconds: seconds ? Number(seconds[1]) : 0,
    };
  });
  for (const index of Object.keys(negatives)) result.shots[index] = { ...(result.shots[index] ?? {}) };
  result.shots = Array.from(result.shots, (c, i) => ({ text: "", seed_offset: 0, seconds: 0, ...(c ?? {}),
    negative: negatives[i] ?? "" }));
  return result;
}

function formatPromptFile(set, shots) {
  const parts = [];
  for (const key of PROMPT_SET_KEYS) if (set[key]?.trim()) parts.push(`=== ${key} ===\n${set[key].trim()}`);
  shots.forEach((shot, i) => {
    if (!shot?.text?.trim()) return;
    const extra = [shot.seed_offset ? `seed ${shot.seed_offset > 0 ? "+" : ""}${shot.seed_offset}` : "",
      shot.seconds ? `${shot.seconds} s` : ""].filter(Boolean).map((e) => ` · ${e}`).join("");
    parts.push(`=== shot ${i + 1}${extra} ===\n${shot.text.trim()}`);
    if (shot.negative?.trim()) parts.push(`=== negative ${i + 1} ===\n${shot.negative.trim()}`);
  });
  return parts.join("\n\n") + "\n";
}

// One optional last_frame_N socket per shot on Generate, beside first_frame.
function syncLastFrames(generate, count) {
  for (let i = 1; i <= count; i++) {
    const name = `last_frame_${i}`;
    if (!generate.inputs?.some((input) => input.name === name)) generate.addInput(name, "IMAGE", { shape: 7 });
  }
  for (let slot = (generate.inputs?.length ?? 0) - 1; slot >= 0; slot--) {
    const match = generate.inputs[slot].name.match(/^last_frame_(\d+)$/);
    if (match && Number(match[1]) > count && generate.inputs[slot].link == null) generate.removeInput(slot);
  }
  grow(generate);
}

function setupShotPrompts(node) {
  const json = widget(node, "shots_json");
  hideWidget(json);
  let entries = [];
  let status = null;
  const read = () => {
    try { entries = JSON.parse(json.value || "[]"); } catch { entries = []; }
    if (!Array.isArray(entries)) entries = [];
  };
  const write = () => {
    let last = entries.length;
    while (last && !entries[last - 1]?.text && !entries[last - 1]?.seed_offset && !entries[last - 1]?.seconds
      && !entries[last - 1]?.negative) last--;
    json.value = JSON.stringify(Array.from(entries.slice(0, last), (entry) => entry ?? { text: "", seed_offset: 0, seconds: 0 }));
    app.graph?.setDirtyCanvas(true, false);
  };
  const lastSaved = () => status?.last_clip ?? 0;
  const firstToGenerate = () => widget(node, "first_shot").value || lastSaved() + 1;
  const shotCount = () => {
    const count = widget(activeLongTake(), "shot_count")?.value;
    if (count) return count;
    let last = entries.length;
    while (last && !entries[last - 1]?.text?.trim()) last--;
    return Math.max(1, last + 1 - firstToGenerate() + 1);
  };
  node.mmh3ShotCount = shotCount;
  const needed = () => Math.max(1, firstToGenerate() + shotCount() - 1);

  const editor = document.createElement("div");
  Object.assign(editor.style, { display: "flex", flexDirection: "column", gap: "6px", overflow: "auto",
    boxSizing: "border-box", padding: "2px" });
  const negativeHeight = 40;
  const blockHeight = 132 + negativeHeight + 3;
  const boxes = [];
  const editorWidget = node.addDOMWidget("shot_editor", "mmh3_shot_editor", editor, {
    serialize: false,
    getMinHeight: () => Math.min(needed(), 3) * blockHeight,
    getMaxHeight: () => needed() * blockHeight + 8,
  });
  editorWidget.serialize = false;
  const info = addTextBlock(node, "mmh3_prompts_status", "mmh3-status");

  const field = (tag, attrs, style) => {
    const el = document.createElement(tag);
    Object.assign(el, attrs);
    Object.assign(el.style, { background: "var(--comfy-input-bg, #222)", color: "var(--input-text, #ddd)",
      border: "1px solid var(--border-color, #444)", borderRadius: "4px", font: "12px sans-serif",
      boxSizing: "border-box", ...style });
    return el;
  };

  let noun = boxNoun();
  const render = () => {
    noun = boxNoun();
    const count = needed();
    const first = firstToGenerate();
    editor.replaceChildren();
    boxes.length = 0;
    for (let i = 0; i < count; i++) {
      const entry = entries[i] ?? { text: "", seed_offset: 0, seconds: 0 };
      const done = i + 1 < first;
      const linked = node.inputs?.find((input) => input.name === `text_${i + 1}`)?.link != null;
      const block = document.createElement("div");
      Object.assign(block.style, { display: "flex", flexDirection: "column", gap: "3px", opacity: done ? 0.45 : 1 });
      const row = document.createElement("div");
      Object.assign(row.style, { display: "flex", gap: "6px", alignItems: "center", font: "12px sans-serif",
        color: "var(--descrip-text, #aaa)" });
      const label = document.createElement("span");
      label.textContent = `${noun} ${i + 1}${done ? " · saved" : linked ? " · linked" : ""}`;
      label.style.flex = "1";
      const seed = field("input", { type: "number", step: 1, value: entry.seed_offset ?? 0, title: "Seed offset" },
        { width: "64px" });
      const seconds = field("input", { type: "number", step: 0.1, min: 0, value: entry.seconds ?? 0,
        title: "Length in seconds (0 uses the shot settings)" }, { width: "64px" });
      const text = field("textarea", { value: entry.text ?? "", readOnly: linked, placeholder: linked
        ? "Linked: the text lands here when you queue and stays when you unlink."
        : done
        ? "Already generated; kept so a resume has every earlier prompt."
        : `${noun} description. Lines starting overall_soundscape: or non_diegetic_music: override the shared ones.` },
        { width: "100%", height: `${blockHeight - negativeHeight - 33}px`, resize: "vertical", padding: "4px",
          opacity: linked ? 0.7 : 1 });
      const negative = field("textarea", { value: entry.negative ?? "", placeholder:
        `Negative for ${noun.toLowerCase()} ${i + 1}. Empty uses the shared negative. Needs H3 Forge NAG on the model line.` },
        { width: "100%", height: `${negativeHeight}px`, resize: "vertical", padding: "4px" });
      const update = () => {
        entries[i] = { text: text.value, seed_offset: Number(seed.value) || 0, seconds: Number(seconds.value) || 0 };
        if (negative.value.trim()) entries[i].negative = negative.value;
        write();
        // Without a Long take the count follows the text, so typing into the last box can add the next one.
        if (needed() !== boxes.length) {
          const active = document.activeElement === text;
          const [from, to] = [text.selectionStart, text.selectionEnd];
          render();
          if (active) { boxes[i].focus(); boxes[i].setSelectionRange(from, to); }
        }
      };
      for (const el of [seed, seconds, text, negative]) {
        el.addEventListener("input", update);
        el.addEventListener("keydown", (e) => e.stopPropagation());
      }
      row.append(label, "seed +", seed, "sec", seconds);
      block.append(row, text, negative);
      editor.append(block);
      boxes[i] = text;
    }
    syncInputs(count);
    info.element.textContent = status?.exists
      ? `${status.run}: ${Object.keys(status.clips).length} takes saved` + (lastSaved() ? `, last is ${lastSaved()}` : "")
      : `${currentRun() ?? "No run node"}: nothing saved yet`;
    grow(node);
  };

  // Each box gets a text socket; linked text replaces the box.
  const syncInputs = (count) => {
    for (let i = 1; i <= count; i++) {
      const name = `text_${i}`;
      if (!node.inputs?.some((input) => input.name === name)) node.addInput(name, "STRING", { shape: 7, label: `text ${i}` });
    }
    for (let slot = (node.inputs?.length ?? 0) - 1; slot >= 0; slot--) {
      const match = node.inputs[slot].name.match(/^text_(\d+)$/);
      if (match && Number(match[1]) > count && node.inputs[slot].link == null) node.removeInput(slot);
    }
    for (const generate of nodesOfType("MMH3GenerateTakes")) syncLastFrames(generate, count);
  };
  node.mmh3Needed = needed;

  // Text that arrived through a socket is written into its box, so it is kept and editable after unlinking. The box
  // itself is updated even while another field has focus, or editing that field would save the old text back.
  node.mmh3Linked = (items) => {
    for (const { shot, text } of items) {
      entries[shot - 1] = { ...(entries[shot - 1] ?? { seed_offset: 0, seconds: 0 }), text };
      if (boxes[shot - 1]) boxes[shot - 1].value = text;
    }
    write();
    if (!editor.contains(document.activeElement)) render();
  };
  // A new draft from the prompt writer is written into the boxes and the shared fields once; hand edits made after it
  // are kept until the writer sends a different draft (draft_applied holds the one already written).
  const applied = widget(node, "draft_applied");
  if (applied) hideWidget(applied);
  node.mmh3Draft = (drafts) => {
    for (const draft of drafts) {
      draft.shots.forEach((text, offset) => {
        const i = draft.start - 1 + offset;
        entries[i] = { ...(entries[i] ?? { seed_offset: 0, seconds: 0 }), text };
        if (boxes[i]) boxes[i].value = text;
      });
      for (const key of ["soundscape", "music", "reference_sections"]) {
        if (draft[key] != null && widget(node, key)) widget(node, key).value = draft[key];
      }
      if (applied) applied.value = draft.id;
    }
    write();
    if (!editor.contains(document.activeElement)) render();
  };
  const connectionsChange = node.onConnectionsChange;
  node.onConnectionsChange = function (type, slot, ...args) {
    const result = connectionsChange?.apply(this, [type, slot, ...args]);
    if (type === LiteGraph.INPUT && this.inputs?.[slot]?.name?.startsWith("text_")) render();
    return result;
  };

  const fill = (data) => {
    for (const key of PROMPT_SET_KEYS) {
      if (data[key] != null && widget(node, key)) widget(node, key).value = data[key];
    }
    entries = data.shots.map((c) => ({ text: c.text ?? "", seed_offset: c.seed_offset ?? 0, seconds: c.seconds ?? 0,
      ...(c.negative ? { negative: c.negative } : {}) }));
    write();
    render();
  };

  const menu = (items, event) => new LiteGraph.ContextMenu(items, { event, scale: 1.2 });

  node.addWidget("button", "Load prompts…", null, async (_, __, ___, event) => {
    let files = [];
    try {
      const response = await api.fetchApi("/userdata?dir=workflows&recurse=true&split=false&full_info=true");
      files = response.ok ? (await response.json()).filter((f) => f.path.endsWith(".txt")) : [];
    } catch { files = []; }
    const fromComputer = () => {
      const input = Object.assign(document.createElement("input"), { type: "file", accept: ".txt,text/plain" });
      input.onchange = async () => input.files[0] && fill(parsePromptFile(await input.files[0].text()));
      input.click();
    };
    const fromRun = async () => {
      const data = await fetchRun(currentRun(), true);
      if (!data?.exists) return alert("The run folder has no saved takes.");
      const shots = [];
      for (const [index, shot] of Object.entries(data.clips)) {
        // A saved negative is the one the shot ran with: its own, or the shared one. Only a different one is the shot's own.
        const own = shot.negative && shot.negative !== (data.prompt_set?.negative ?? "") ? { negative: shot.negative } : {};
        shots[Number(index) - 1] = { text: shot.text ?? shot.prompt, seed_offset: shot.seed_offset, seconds: shot.seconds, ...own };
      }
      fill({ ...(data.prompt_set ?? {}), shots: Array.from(shots, (c) => c ?? { text: "" }) });
    };
    menu([
      { content: "From this computer…", callback: fromComputer },
      { content: "From the run folder", callback: fromRun },
      null,
      ...files.map((f) => ({ content: f.path, callback: async () => {
        const response = await api.fetchApi(`/userdata/${encodeURIComponent(`workflows/${f.path}`)}`);
        if (response.ok) fill(parsePromptFile(await response.text()));
      } })),
    ], event);
  }, { serialize: false });

  node.addWidget("button", "Save prompts…", null, async () => {
    const name = prompt("Save prompts as (in workflows/prompts/):", currentRun() ?? "prompts");
    if (!name) return;
    const set = Object.fromEntries(PROMPT_SET_KEYS.map((key) => [key, widget(node, key)?.value ?? ""]));
    const path = `workflows/prompts/${name.replace(/[^\w.-]+/g, "_")}.txt`;
    const response = await api.fetchApi(`/userdata/${encodeURIComponent(path)}?overwrite=true`, {
      method: "POST", body: formatPromptFile(set, entries), headers: { "Content-Type": "text/plain" } });
    if (!response.ok) alert(`Could not save ${path}: ${response.status}`);
  }, { serialize: false });

  {
    const w = widget(node, "first_shot");
    const callback = w.callback;
    w.callback = function (...args) { const r = callback?.apply(this, args); render(); return r; };
  }
  const refresh = async () => {
    const data = await fetchRun(currentRun());
    const changed = JSON.stringify(data?.clips && Object.keys(data.clips)) !== JSON.stringify(status?.clips && Object.keys(status.clips))
      || data?.run !== status?.run;
    status = data;
    if ((changed || noun !== boxNoun()) && !editor.contains(document.activeElement)) render();
  };
  node.mmh3Timer = setInterval(refresh, 3000);
  node.mmh3Reload = () => { read(); render(); };
  read();
  render();
  refresh();
}

// Readouts and pickers ---------------------------------------------------------------------------------------

function widgetEnding(node, suffix) {
  return node?.widgets?.find((w) => w.name === suffix || w.name?.endsWith(`.${suffix}`));
}

function setupShotSettings(node) {
  const { element } = addTextBlock(node, "mmh3_readout", "mmh3-readout");
  const update = () => {
    const seconds = widget(node, "seconds")?.value ?? 15;
    const frames = secondsToFrames(seconds);
    const shape = ASPECT_RATIOS[widget(node, "aspect_ratio")?.value];
    const [width, height] = shape
      ? shapeSize(shape, widgetEnding(node, "megapixels")?.value)
      : [widgetEnding(node, "width")?.value ?? 0, widgetEnding(node, "height")?.value ?? 0];
    const prompts = nodesOfType("MMH3ShotPrompts")[0];
    const count = prompts?.mmh3ShotCount?.() ?? 1;
    let entries = [];
    try { entries = JSON.parse(widget(prompts, "shots_json")?.value || "[]"); } catch { entries = []; }
    const start = widget(prompts, "first_shot")?.value || 1;
    let total = 0;
    for (let i = start; i < start + count; i++) {
      const own = entries[i - 1]?.seconds;
      total += (own ? secondsToFrames(own) : frames) / 24;
    }
    const enhance = nodesOfType("MMH3EnhanceSettings")[0];
    const method = widget(enhance, "interpolation")?.value ?? "off";
    const factor = method === "off" ? 1 : (widgetEnding(enhance, "multiplier")?.value ?? 2);
    const draft = widget(nodesOfType("MMH3Run")[0], "draft")?.value;
    const box = boxNoun().toLowerCase();
    element.textContent = `${width}×${height} (${(width * height / 1e6).toFixed(2)} MP)\n`
      + `${frames} f = ${(frames / 24).toFixed(1)} s per ${box} · ${count} ${box}${count > 1 ? "s" : ""}`
      + ` ≈ ${total.toFixed(1)} s · ${24 * factor} fps` + (factor > 1 ? ` after ${method} ×${factor}` : "")
      + (draft ? " · draft: half size, ≤ 5.2 s" : "")
      + (seconds > 15.1 ? "\nLonger than H3's ~15 s training range." : "");
  };
  node.mmh3Timer = setInterval(update, 1000);
  update();
}

// The boxes follow shot_count, which lives on Long take.
function setupLongTake(node) {
  const w = widget(node, "shot_count");
  if (!w) return;
  const callback = w.callback;
  w.callback = function (...args) {
    const r = callback?.apply(this, args);
    nodesOfType("MMH3ShotPrompts").forEach((prompts) => prompts.mmh3Reload?.());
    return r;
  };
}

function setupSuffix(node) {
  node.addWidget("button", "Pick from run…", null, async (_, __, ___, event) => {
    const data = await fetchRun(currentRun(), true);
    const suffixes = data?.suffixes ?? [];
    const pick = (value) => { widget(node, "suffix").value = value; app.graph?.setDirtyCanvas(true, true); };
    new LiteGraph.ContextMenu([
      { content: "auto (name after settings / newest)", callback: () => pick("auto") },
      null,
      ...(suffixes.length ? suffixes.map((s) => ({ content: s + (s === data.latest_suffix ? "  (newest)" : ""),
        callback: () => pick(s) })) : [{ content: "No enhancements in this run yet", disabled: true }]),
    ], { event, scale: 1.2 });
  }, { serialize: false });
}

// Speed preset -----------------------------------------------------------------------------------------------

const PRESET_PREFIX = "preset.";
const PRESET_SELECT = "mmh3.selectPreset";

function presetValues(node) {
  return Object.fromEntries((node.widgets ?? []).filter((w) => w.name?.startsWith(PRESET_PREFIX))
    .map((w) => [w.name.slice(PRESET_PREFIX.length), w.value]));
}

async function fetchPresets() {
  const response = await api.fetchApi("/mmh3/speed_presets");
  return response.ok ? response.json() : {};
}

async function refused(response, doing) {
  if (response.ok) return false;
  const body = await response.json().catch(() => ({}));
  alert(body.error ?? `Could not ${doing}: ${response.status}`);
  return true;
}

function setPreset(node, name, values = {}) {
  const combo = widget(node, "preset");
  if (!combo?.options?.values?.includes?.(name)) return;
  combo.value = name;
  for (const [key, value] of Object.entries(values)) {
    const w = widget(node, PRESET_PREFIX + key);
    if (w) w.value = value;
  }
}

// A dropdown's entries are fixed when its node is created, so only a reload shows a saved or deleted preset. The page
// may reload before the browser has stored the graph, so what must change on a node is applied again afterwards.
function reloadPresets(message, pending) {
  if (!confirm(`${message}\n\nReload the page now to update the preset list? Your graph comes back as it is.`)) return;
  if (pending.length) sessionStorage.setItem(PRESET_SELECT, JSON.stringify(pending));
  location.reload();
}

function applyPendingPresets() {
  const pending = JSON.parse(sessionStorage.getItem(PRESET_SELECT) ?? "[]");
  const nodes = nodesOfType("MMH3SpeedPreset");
  const ready = pending.filter(({ node }) => nodes.some((n) => n.id === node));
  if (!ready.length) return;
  sessionStorage.removeItem(PRESET_SELECT);
  for (const { node, name, values } of ready) setPreset(nodes.find((n) => n.id === node), name, values);
}

async function deletePreset(name) {
  if (!confirm(`Delete the saved preset "${name}"?`)) return;
  const response = await api.fetchApi(`/mmh3/speed_presets?name=${encodeURIComponent(name)}`, { method: "DELETE" });
  if (await refused(response, "delete it")) return;
  // A node on this preset moves to Custom with the same settings, so the graph still runs.
  const moved = nodesOfType("MMH3SpeedPreset").filter((node) => widget(node, "preset")?.value === name)
    .map((node) => ({ node: node.id, name: "Custom", values: presetValues(node) }));
  for (const { node, name: custom, values } of moved) setPreset(app.graph.getNodeById(node), custom, values);
  reloadPresets(`Deleted "${name}".`, moved);
}

function setupSpeedPreset(node) {
  const save = node.addWidget("button", "Save as preset…", null, async () => {
    const saved = await fetchPresets();
    const current = widget(node, "preset")?.value;
    const name = prompt("Save these speed settings as:", Object.hasOwn(saved, current) ? current : "")?.trim();
    if (!name || (Object.hasOwn(saved, name) && !confirm(`Replace the saved preset "${name}"?`))) return;
    const response = await api.fetchApi("/mmh3/speed_presets", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ name, values: presetValues(node) }) });
    if (await refused(response, "save it")) return;
    reloadPresets(`Saved "${name}".`, [{ node: node.id, name }]);
  }, { serialize: false });
  const remove = node.addWidget("button", "Delete preset…", null, async (_, __, ___, event) => {
    const names = Object.keys(await fetchPresets()).sort((a, b) => a.localeCompare(b));
    new LiteGraph.ContextMenu(names.length
      ? names.map((name) => ({ content: name, callback: () => deletePreset(name) }))
      : [{ content: "No saved presets yet", disabled: true }], { event, scale: 1.2 });
  }, { serialize: false });
  // Out of the saved values, so settings added to the node later still line up.
  save.serialize = remove.serialize = false;
}

// Shot prompt writer -----------------------------------------------------------------------------------------

// Picking a listed model can start a 56 GB download at the next queue, so the node says which ones would.
// What the writer needs from the rest of the graph, sent as its graph_context input at every queue (writer.graph_view):
// the Long take's continuity and whether it gets reference images, and the RefMods the graph loads. As an input it
// changes the writer's cache key, which a value read from the hidden prompt would not.
const NO_REFMOD = "(none)";
// Active nodes of a type as the writer sees them: its own graph first (it may sit in a subgraph), then the root graph,
// then any other subgraph. The nearest scope that has one wins.
function nearestActive(node, type) {
  const root = app.graph;
  const scopes = [node?.graph, root, ...(root?.subgraphs?.values?.() ?? [])].filter(Boolean);
  for (const scope of [...new Set(scopes)]) {
    const found = (scope._nodes ?? scope.nodes ?? []).filter((n) => (n.type === type || n.comfyClass === type) && n.mode === 0);
    if (found.length) return found;
  }
  return [];
}
function writerContext(node) {
  // Several Long takes that disagree: no telling which one this writer feeds, so say so and let the writer ask.
  const takes = nearestActive(node, "MMH3LongTake").map((n) => ({
    continuity: widget(n, "continuity")?.value === "one take" ? "one take" : "relay",
    take_references: (n.inputs ?? []).some((i) => /^reference_\d+$/.test(i.name) && i.link != null),
  }));
  const take = takes[0];
  const ambiguous = takes.some((o) => o.continuity !== take.continuity || o.take_references !== take.take_references);
  const bridges = nearestActive(node, "MiniMaxH3RefModContinuumBridge");
  const refmods = [];
  if (!bridges.length || bridges.some((n) => widget(n, "enable")?.value !== false)) {
    for (const loader of nearestActive(node, "MiniMaxH3RefModsLoader")) {
      for (const w of loader.widgets ?? []) {
        const slot = w.name?.match(/^mod_(\d+)$/)?.[1];
        if (!slot || typeof w.value !== "string" || !w.value || w.value === NO_REFMOD) continue;
        if (Number(widget(loader, `strength_${slot}`)?.value ?? 1) === 0) continue;
        if (!refmods.includes(w.value)) refmods.push(w.value);
      }
    }
  }
  // MMH3 • References attaches the RefMods it picks ("refmod: <name>") and may hand Generate reference pictures.
  for (const refs of nearestActive(node, "MMH3References")) {
    for (const w of refs.widgets ?? []) {
      if (!/^item_\d+$/.test(w.name ?? "") || typeof w.value !== "string" || !w.value.startsWith("refmod: ")) continue;
      const name = w.value.slice("refmod: ".length);
      if (!refmods.includes(name)) refmods.push(name);
    }
  }
  if (ambiguous) return JSON.stringify({ ambiguous: true, refmods });
  return JSON.stringify({
    continuity: take ? take.continuity : "relay",
    take_references: take ? take.take_references : null,
    refmods,
  });
}

function setupWriter(node) {
  const context = widget(node, "graph_context");
  if (context) {
    hideWidget(context);
    context.serializeValue = () => writerContext(node);
  }
  const { element } = addTextBlock(node, "mmh3_model_status", "mmh3-status");
  const model = widget(node, "model");
  let status = {};
  const show = () => { element.textContent = status[model?.value] ?? ""; };
  const callback = model?.callback;
  if (model) model.callback = function (...args) { const r = callback?.apply(this, args); show(); return r; };
  // Linked, the options wire owns shot count, length and continuity, and References owns the labels and RefMod notes.
  const fold = () => {
    setFolded(node, ["shots", "seconds", "continuity"], linked(node, "options"));
    setFolded(node, ["reference_labels", "refmods"], linked(node, "references"));
    grow(node);
  };
  const connectionsChange = node.onConnectionsChange;
  node.onConnectionsChange = function (...args) { const r = connectionsChange?.apply(this, args); fold(); return r; };
  node.mmh3Reload = () => { show(); fold(); };
  fold();
  api.fetchApi("/mmh3/llm_models").then((r) => (r.ok ? r.json() : {})).then((data) => { status = data; show(); grow(node); })
    .catch(() => {});
}

function setupGenerate(node) {
  syncLastFrames(node, nodesOfType("MMH3ShotPrompts")[0]?.mmh3Needed?.() ?? 1);
  node.addWidget("button", "⟳ New take of last shot", null, async () => {
    const action = widget(node, "action");
    if (!action) return;
    const previous = action.value;
    action.value = "reroll last";
    state.rerolling = true;
    try {
      await app.queuePrompt(0, 1);
    } finally {
      action.value = previous;
      state.rerolling = false;
      app.graph?.setDirtyCanvas(true, true);
    }
  }, { serialize: false });
}

// Status, run-number updates and notifications ---------------------------------------------------------------

function showStatus(node, lines) {
  let block = node.mmh3Status;
  if (!block) {
    block = node.mmh3Status = addTextBlock(node, "mmh3_status", "mmh3-status");
    grow(node);
  }
  block.element.textContent = lines.join("\n");
}

function chime() {
  try {
    const context = new AudioContext();
    [660, 880].forEach((frequency, i) => {
      const oscillator = context.createOscillator();
      const gain = context.createGain();
      oscillator.frequency.value = frequency;
      gain.gain.setValueAtTime(0.15, context.currentTime + i * 0.18);
      gain.gain.exponentialRampToValueAtTime(0.001, context.currentTime + i * 0.18 + 0.35);
      oscillator.connect(gain).connect(context.destination);
      oscillator.start(context.currentTime + i * 0.18);
      oscillator.stop(context.currentTime + i * 0.18 + 0.4);
    });
  } catch { /* no audio */ }
}

function notify(message, { browser = true, sound = true } = {}) {
  if (sound) chime();
  if (browser && "Notification" in window && Notification.permission === "granted") {
    new Notification("ComfyUI", { body: message });
  }
}

api.addEventListener("executed", ({ detail }) => {
  const node = app.graph?.getNodeById(Number(detail?.node));
  const output = detail?.output ?? {};
  if (node && STATUS_TYPES.has(node.type) && output.text?.length) showStatus(node, output.text);
  for (const moved of output.mmh3_run ?? []) {
    const run = nodesOfType("MMH3Run")[0];
    const number = widget(run, "run_number");
    if (number && moved.number && moved.reassigned && number.value !== moved.number) {
      number.value = moved.number;
      app.graph?.setDirtyCanvas(true, true);
    }
    state.runs.delete(moved.run);
  }
  for (const done of output.mmh3_notify ?? []) notify(done.message, done);
  if (output.mmh3_linked_text?.length) node?.mmh3Linked?.(output.mmh3_linked_text);
  if (output.mmh3_draft?.length) node?.mmh3Draft?.(output.mmh3_draft);
});

api.addEventListener("execution_error", ({ detail }) => {
  const watcher = nodesOfType("MMH3Notify").find((n) => n.mode === 0);
  if (!watcher) return;
  notify(`Queue failed: ${detail?.exception_message ?? "see the console"}`, {
    browser: widget(watcher, "browser_notification")?.value, sound: widget(watcher, "sound")?.value });
});

// rgthree names its group toggles after the group id, and Vue nodes key widgets by name, so groups sharing an id
// (the first cockpit graphs did) draw as one toggle. Give any repeated or non-numeric group id a fresh number.
function repairGroupIds(graph) {
  const groups = graph?._groups ?? graph?.groups ?? [];
  const seen = new Set();
  let next = Math.max(0, graph?.state?.lastGroupId ?? 0, ...groups.map((g) => g.id).filter(Number.isInteger)) + 1;
  let changed = false;
  for (const group of groups) {
    if (!Number.isInteger(group.id) || seen.has(group.id)) {
      group.id = next++;
      changed = true;
    }
    seen.add(group.id);
  }
  if (changed && graph.state) graph.state.lastGroupId = Math.max(graph.state.lastGroupId ?? 0, next - 1);
  return changed;
}

// Values a Speed preset held before it gained refinement's sampler, scheduler and denoise, the preset name included.
const OLD_SPEED_VALUES = { "Turbo 4-step": 9, "Turbo 8-step": 9, "Full 30-step": 5 };

// refine_denoise moved from Enhance settings to the Speed preset. Saved values go by position, so a graph from before
// the move would read the old denoise as its latent upscale: take it out, and give it to the preset.
function migrateRefineDenoise(graph) {
  const nodes = graph?.nodes ?? [];
  const enhance = nodes.find((n) => n.type === "MMH3EnhanceSettings" && typeof n.widgets_values?.[1] === "number");
  if (!enhance) return;
  const [denoise] = enhance.widgets_values.splice(1, 1);
  for (const node of nodes) {
    if (node.type !== "MMH3SpeedPreset" || !Array.isArray(node.widgets_values)) continue;
    const size = (OLD_SPEED_VALUES[node.widgets_values[0]] ?? 10) + 2;
    const values = node.widgets_values.slice(0, size);
    while (values.length < size) values.push("same as generation");
    node.widgets_values = [...values, denoise];
  }
}

// reference_sections moved from the Long take (the last value of its one-take settings) to Shot prompts (its value after
// shots_json). Move a saved graph's text across, and a link into the old socket follows it to the new one.
const LONG_TAKE_SECTIONS = 6;
const SHOT_PROMPTS_SECTIONS = 6;

function migrateReferenceSections(graph) {
  const nodes = graph?.nodes ?? [];
  // Before the move, the shot editor and buttons saved null in the slot reference_sections now takes.
  for (const node of nodes) {
    const values = node.type === "MMH3ShotPrompts" && node.widgets_values;
    // Only the layout with shot_count second; after migrateShotCount the editor's null sits one slot later.
    if (Array.isArray(values) && typeof values[1] === "number" && values.length > SHOT_PROMPTS_SECTIONS
        && typeof values[SHOT_PROMPTS_SECTIONS] !== "string") {
      values[SHOT_PROMPTS_SECTIONS] = "";
    }
  }
  // shot_count now follows the one take's values, so a number there is not the text.
  const take = nodes.find((n) => n.type === "MMH3LongTake" && n.widgets_values?.[0] === "one take"
    && typeof n.widgets_values[LONG_TAKE_SECTIONS] === "string");
  const oldSocket = take?.inputs?.findIndex((input) => input.name === "reference_sections") ?? -1;
  if (!take && oldSocket < 0) return;
  const target = nodes.find((n) => n.type === "MMH3ShotPrompts");
  const text = take ? take.widgets_values.splice(LONG_TAKE_SECTIONS)[0] : "";
  if (target && Array.isArray(target.widgets_values) && typeof text === "string" && text.trim()
      && !target.widgets_values[SHOT_PROMPTS_SECTIONS]?.trim()) {
    while (target.widgets_values.length < SHOT_PROMPTS_SECTIONS) target.widgets_values.push("");
    target.widgets_values[SHOT_PROMPTS_SECTIONS] = text;
  }
  if (!take || oldSocket < 0) return;
  const [socket] = take.inputs.splice(oldSocket, 1);
  const links = graph.links ?? [];
  // Saved links are [id, origin, origin_slot, target, target_slot, type] arrays, or objects in newer graphs.
  const get = (link, key, index) => (Array.isArray(link) ? link[index] : link[key]);
  const set = (link, key, index, value) => { if (Array.isArray(link)) link[index] = value; else link[key] = value; };
  for (const link of links) {
    if (get(link, "target_id", 3) === take.id && get(link, "target_slot", 4) > oldSocket) {
      set(link, "target_slot", 4, get(link, "target_slot", 4) - 1);
    }
  }
  if (socket.link == null) return;
  const link = links.find((l) => get(l, "id", 0) === socket.link);
  if (!link) return;
  if (!target) {
    graph.links = links.filter((l) => l !== link);
    const origin = nodes.find((n) => n.id === get(link, "origin_id", 1));
    const output = origin?.outputs?.[get(link, "origin_slot", 2)];
    if (output?.links) output.links = output.links.filter((id) => id !== socket.link);
    return;
  }
  target.inputs ??= [];
  let slot = target.inputs.findIndex((input) => input.name === "reference_sections");
  if (slot < 0) {
    target.inputs.push({ name: "reference_sections", type: "STRING", widget: { name: "reference_sections" }, link: null });
    slot = target.inputs.length - 1;
  }
  target.inputs[slot].link = socket.link;
  set(link, "target_id", 3, target.id);
  set(link, "target_slot", 4, slot);
}

// shot_count moved from Shot prompts (its second value, after first_shot) to Long take (after the continuity values: just
// "relay", or "one take" and its five settings). Runs after migrateReferenceSections, which expects the old layout.
const LONG_TAKE_RELAY_VALUES = 1;
const LONG_TAKE_ONE_TAKE_VALUES = 6;

function migrateShotCount(graph) {
  // Nodes inside saved subgraphs have their own nodes and links.
  for (const scope of [graph, ...(graph?.definitions?.subgraphs ?? [])]) migrateShotCountIn(scope);
}

// Saved links are [id, origin, origin_slot, target, target_slot, type] arrays, or objects in newer graphs.
const linkGet = (link, key, index) => (Array.isArray(link) ? link[index] : link[key]);
const linkSet = (link, key, index, value) => { if (Array.isArray(link)) link[index] = value; else link[key] = value; };

// A shot_count turned into an input has a socket on Shot prompts, maybe linked: it follows the value to Long take.
function moveShotCountSocket(scope, from, to) {
  const slot = from.inputs?.findIndex((input) => input.name === "shot_count") ?? -1;
  if (slot < 0) return;
  const [socket] = from.inputs.splice(slot, 1);
  const links = scope.links ?? [];
  for (const link of links) {
    if (linkGet(link, "target_id", 3) === from.id && linkGet(link, "target_slot", 4) > slot) {
      linkSet(link, "target_slot", 4, linkGet(link, "target_slot", 4) - 1);
    }
  }
  if (socket.link == null) return;
  const link = links.find((l) => linkGet(l, "id", 0) === socket.link);
  if (!link) return;
  if (!to || to.inputs?.some((input) => input.name === "shot_count" && input.link != null)) {
    scope.links = links.filter((l) => l !== link);
    const origin = (scope.nodes ?? []).find((n) => n.id === linkGet(link, "origin_id", 1));
    const output = origin?.outputs?.[linkGet(link, "origin_slot", 2)];
    if (output?.links) output.links = output.links.filter((id) => id !== socket.link);
    return;
  }
  to.inputs ??= [];
  let target = to.inputs.findIndex((input) => input.name === "shot_count");
  if (target < 0) {
    to.inputs.push({ name: "shot_count", type: "INT", widget: { name: "shot_count" }, link: null });
    target = to.inputs.length - 1;
  }
  to.inputs[target].link = socket.link;
  linkSet(link, "target_id", 3, to.id);
  linkSet(link, "target_slot", 4, target);
}

function migrateShotCountIn(graph) {
  const nodes = graph?.nodes ?? [];
  const prompts = nodes.filter((n) => n.type === "MMH3ShotPrompts" && Array.isArray(n.widgets_values)
    && typeof n.widgets_values[1] === "number");
  if (!prompts.length) return;
  const take = nodes.find((n) => n.type === "MMH3LongTake" && n.mode === 0) ?? nodes.find((n) => n.type === "MMH3LongTake");
  for (const node of prompts) {
    const [count] = node.widgets_values.splice(1, 1);
    if (node.widgets_values_named) delete node.widgets_values_named.shot_count;
    const first = node === prompts[0];
    moveShotCountSocket(graph, node, first ? take : null);
    if (!take || !first || !Array.isArray(take.widgets_values) || !(count >= 1)) continue;
    const values = take.widgets_values;
    const size = values[0] === "one take" ? LONG_TAKE_ONE_TAKE_VALUES : LONG_TAKE_RELAY_VALUES;
    // A Long take that already has its shot_count keeps it.
    if (values.length > size && typeof values[size] === "number") continue;
    while (values.length < size) values.push(null);
    values[size] = count;
    if (take.widgets_values_named) take.widgets_values_named.shot_count = count;
  }
}

// Shot settings named sizes until 2026-11-13; it names shapes now, and megapixels sets the size. Rename saved values.
const RENAMED_RESOLUTIONS = {
  "9:16 · 768×1344": "9:16", "9:16 · 864×1536": "9:16", "≈9:16 · 544×960": "9:16", "≈9:16": "9:16", "≈16:9": "16:9", "16:9 · 1344×768": "16:9",
  "16:9 · 1536×864": "16:9", "1:1 · 1024×1024": "1:1", "4:3 · 1152×864": "4:3", "3:4 · 864×1152": "3:4",
  "21:9 · 1536×640": "21:9", "≈720p · 1280×704": "≈720p",
};

// megapixels is a free number on every shape. From 2026-11-13 to 2026-11-19 an exact shape offered a list of exact
// sizes, which saved as a string such as "1.33"; load it as that number, and the backend snaps it to the exact size.
function migrateResolutions(graph) {
  for (const node of graph?.nodes ?? []) {
    const values = node.type === "MMH3ShotSettings" && node.widgets_values;
    if (!Array.isArray(values)) continue;
    // The frontend loads widgets_values_named over widgets_values; older saves carry a stale copy there
    // ("resolution": "9:16 · 768×1344"), which would undo this migration. The positional values are the truth.
    delete node.widgets_values_named;
    if (RENAMED_RESOLUTIONS[values[0]]) values[0] = RENAMED_RESOLUTIONS[values[0]];
    const shape = ASPECT_RATIOS[values[0]];
    if (shape && values.length === 3 && typeof values[1] === "string" && Number.isFinite(Number(values[1]))) {
      values[1] = Number(values[1]);
    } else if (values[0] === "custom" && values.length === 5) {
      values.splice(3, 1);
    }
  }
}

app.registerExtension({
  name: "mmh3.cockpit",
  beforeConfigureGraph(graph) {
    migrateResolutions(graph);
    migrateRefineDenoise(graph);
    migrateReferenceSections(graph);
    migrateShotCount(graph);
  },
  afterConfigureGraph() {
    if (repairGroupIds(app.graph)) app.graph.setDirtyCanvas(true, true);
    const count = nodesOfType("MMH3ShotPrompts")[0]?.mmh3Needed?.() ?? 1;
    for (const generate of nodesOfType("MMH3GenerateTakes")) syncLastFrames(generate, count);
    applyPendingPresets();
  },
  nodeCreated(node) {
    const type = node.comfyClass ?? node.type;
    const setup = { MMH3Run: setupRun, MMH3ShotPrompts: setupShotPrompts, MMH3ShotSettings: setupShotSettings,
      MMH3EnhancementSuffix: setupSuffix, MMH3GenerateTakes: setupGenerate, MMH3SpeedPreset: setupSpeedPreset,
      MMH3ShotPromptWriter: setupWriter, MMH3LongTake: setupLongTake }[type];
    if (setup) setup(node);
    if (type === "MMH3Notify" && "Notification" in window && Notification.permission === "default") {
      Notification.requestPermission().catch(() => {});
    }
    const removed = node.onRemoved;
    node.onRemoved = function (...args) {
      clearInterval(this.mmh3Timer);
      return removed?.apply(this, args);
    };
  },
  loadedGraphNode(node) {
    // shots_json arrives after nodeCreated when a workflow loads; redraw the boxes from it.
    node.mmh3Reload?.();
  },
});
