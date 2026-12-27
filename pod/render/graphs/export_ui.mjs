// Turn API-format graphs into UI-format workflows with ComfyUI's own frontend, so widget order and
// dynamic widgets are the frontend's. Usage: node export_ui.mjs <server url> <layout.json>
// layout.json: [{name, api: path, ui: path, groups: [...], note: "markdown", nodes: {id: group}}]
import { readFileSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const { chromium } = require("playwright");
const [url, layoutPath, objectInfoPath] = process.argv.slice(2);
const jobs = JSON.parse(readFileSync(layoutPath, "utf8"));
const COLORS = { Models: "#3f789e", Inputs: "#8A8", Prompt: "#a1309b", Sampling: "#b58b2a", Output: "#88A", About: "#444" };

const browser = await chromium.launch();
const page = await browser.newPage({ viewport: { width: 1800, height: 1100 } });
if (objectInfoPath) {
  // Give the frontend the schemas of a server that has every node, whatever this server loaded.
  const info = readFileSync(objectInfoPath, "utf8");
  await page.route(/\/object_info(\?.*)?$/, (route) => route.fulfill({ contentType: "application/json", body: info }));
}
page.on("pageerror", (e) => console.error("pageerror", e.message.slice(0, 300)));
await page.goto(url, { waitUntil: "networkidle" });
await page.waitForFunction(() => window.app && window.app.graph, null, { timeout: 60000 });

let failed = false;
for (const job of jobs) {
  const api = JSON.parse(readFileSync(job.api, "utf8"));
  const result = await page.evaluate(async ({ api, job, COLORS }) => {
    await app.loadApiJson(api, job.name);
    const graph = app.graph;
    const GAP = 60, PAD = 24, TITLE = 40;
    const blocks = [];
    let x = 0;
    // The note sits above the first group.
    const byGroup = {};
    for (const [id, g] of Object.entries(job.nodes)) (byGroup[g] ||= []).push(id);
    let noteHeight = 0;
    const note = LiteGraph.createNode("MarkdownNote");
    note.title = "About this graph";
    note.widgets[0].value = job.note;
    graph.add(note);
    note.size = [760, 300];
    note.pos = [0, 0];
    noteHeight = note.size[1] + TITLE + GAP;
    const missing = [];
    for (const g of job.groups) {
      const ids = byGroup[g] || [];
      let y = noteHeight + TITLE + PAD, width = 0;
      const members = [];
      for (const id of ids) {
        const node = graph.getNodeById(Number(id));
        if (!node) { missing.push(id); continue; }
        const [w, h] = node.computeSize();
        node.size = [Math.max(w, 380), h];
        node.pos = [x + PAD, y + TITLE / 2];
        y += node.size[1] + GAP / 2 + TITLE / 2;
        width = Math.max(width, node.size[0]);
        members.push(node);
      }
      const group = new LiteGraph.LGraphGroup(g);
      group.color = COLORS[g] || "#888";
      group.pos = [x, noteHeight];
      group.size = [width + 2 * PAD, y - noteHeight];
      graph.add(group);
      x += width + 2 * PAD + GAP;
    }
    const { workflow, output } = await app.graphToPrompt();
    return { workflow, output, missing };
  }, { api, job, COLORS });
  if (result.missing.length) { console.error(job.name, "missing nodes", result.missing); failed = true; }
  // Every input written in the spec must come back unchanged. The frontend may add defaults of its own
  // (dynamic widgets such as the video container), and the exported prompt becomes the API file.
  const same = (x, y) => JSON.stringify(x) === JSON.stringify(y);
  for (const [id, n] of Object.entries(api)) {
    const out = result.output[id];
    if (!out || out.class_type !== n.class_type) { failed = true; console.error(job.name, "node", id, "is not", n.class_type, "but", out && out.class_type); continue; }
    for (const [k, v] of Object.entries(n.inputs)) {
      if (!same(v, out.inputs[k])) { failed = true; console.error(job.name, "node", id, k, "wrote", JSON.stringify(v).slice(0, 200), "got", String(JSON.stringify(out.inputs[k])).slice(0, 200)); }
    }
  }
  if (Object.keys(api).length !== Object.keys(result.output).length) { failed = true; console.error(job.name, "node count differs"); }
  const ordered = Object.fromEntries(Object.keys(api).map((id) => [id, result.output[id]]));
  writeFileSync(job.api, JSON.stringify(ordered, null, 2) + "\n");
  writeFileSync(job.ui, JSON.stringify(result.workflow, null, 2) + "\n");
  console.log(job.name, "ui nodes", result.workflow.nodes.length, "exported");
}
await browser.close();
process.exit(failed ? 1 : 0);
