import {$, element, load, save} from "./dom.js";
import {mentionsMe} from "./people.js";
import {highlightNomsu} from "./nomsu.js";
import {formatMessage, formatInline, formatDuration, formatRelative} from "./format.js";
import {run, editAgain} from "./input.js";

// Panels that the rules define, which the server sends as a list of {name, parts} (parts is
// empty when the panel is hidden) or {name, error}. A part is one of {text}, {code},
// {table: {columns, rows}} and {buttons: [{label, run} or {label, fill}]}: a button runs
// its code as if you'd typed it, or puts it in the editor. A table's cell is text, or
// {time} (in seconds since 1970), shown like "3 hours ago", or {duration} (in seconds),
// shown like "2 hours, 3 minutes". Which panels you've closed is remembered by name.
let closedPanels = new Set();
try { closedPanels = new Set(JSON.parse(load("nomic-closed-panels") || "[]")); } catch {}
const isText = (v) => typeof v === "string" || typeof v === "number" || typeof v === "boolean";
const isTime = (v) => v && typeof v === "object" && Number.isFinite(v.time);
const isDuration = (v) => v && typeof v === "object" && Number.isFinite(v.duration);

// A time as how long ago it was, with the time itself when it's hovered over, which
// keepTimesFresh keeps up to date. (A time too far away to be a date is shown as it is.)
function relativeTime(seconds) {
  const date = new Date(seconds * 1000);
  if (Number.isNaN(date.getTime())) return document.createTextNode(String(seconds));
  const node = element("time", "relative", formatRelative(seconds));
  node.dateTime = date.toISOString();
  node.title = date.toLocaleString();
  node.dataset.seconds = String(seconds);
  return node;
}
function keepTimesFresh() {
  for (const node of $("game").querySelectorAll("time.relative")) {
    node.textContent = formatRelative(Number(node.dataset.seconds));
  }
}
setInterval(keepTimesFresh, 30000);

function panelPart(part) {
  if (!part || typeof part !== "object") return element("div", "problem", "This part isn't a table.");
  if (isText(part.text)) {
    const div = element("div", "text");
    div.append(formatMessage(String(part.text)));
    return div;
  }
  if (isText(part.code)) {
    const pre = element("pre", "code");
    pre.innerHTML = highlightNomsu(String(part.code));
    return pre;
  }
  if (part.table && typeof part.table === "object") {
    const table = element("table"), cell = (tag, value) => {
      const td = element(tag);
      if (isText(value)) td.append(...formatInline(String(value)));
      else if (isTime(value)) td.append(relativeTime(value.time));
      else if (isDuration(value)) td.textContent = formatDuration(value.duration);
      return td;
    };
    const columns = Array.isArray(part.table.columns) ? part.table.columns : [], body = element("tbody");
    if (columns.length) {
      const head = element("thead"), tr = element("tr");
      tr.append(...columns.map((c) => {
        const th = cell("th", c);
        th.scope = "col";
        return th;
      }));
      head.append(tr);
      table.append(head);
    }
    for (const row of Array.isArray(part.table.rows) ? part.table.rows : []) {
      const tr = element("tr"), cells = Array.isArray(row) ? row : [row];
      tr.append(...cells.map((c) => cell("td", c)));
      if (cells.some((c) => isText(c) && mentionsMe(String(c)))) tr.className = "me";
      body.append(tr);
    }
    table.append(body);
    return table;
  }
  if (Array.isArray(part.buttons)) {
    const div = element("div", "buttons");
    for (const b of part.buttons) {
      if (!b || typeof b !== "object" || !(isText(b.run) || isText(b.fill))) continue;
      const runs = isText(b.run), text = String(runs ? b.run : b.fill);
      const button = element("button", runs ? "run" : "fill", isText(b.label) ? String(b.label) : text);
      button.type = "button";
      button.disabled = $("send").disabled;
      button.title = text;
      button.addEventListener("click", () => runs ? run(text) : editAgain(text));
      div.append(button);
    }
    return div;
  }
  return element("div", "problem", "This panel has a part it can't show.");
}

export function showPanels(panels) {
  const box = $("game");
  const shown = (panels || []).filter((p) => p && (p.error !== undefined || (Array.isArray(p.parts) && p.parts.length)));
  if (!shown.length) return box.replaceChildren(element("p", null, "The rules don't show anything here yet."));
  box.replaceChildren(...shown.map((panel) => {
    const name = String(panel.name), details = element("details", "panel"), body = element("div", "panel-body");
    details.open = !closedPanels.has(name);
    details.append(element("summary", null, name), body);
    details.addEventListener("toggle", () => {
      // Opening a new panel fires this too, which changes nothing
      if (details.open !== closedPanels.has(name)) return;
      details.open ? closedPanels.delete(name) : closedPanels.add(name);
      save("nomic-closed-panels", JSON.stringify([...closedPanels]));
    });
    if (panel.error !== undefined) body.append(element("div", "problem", String(panel.error)));
    else body.append(...panel.parts.map(panelPart));
    return details;
  }));
}
