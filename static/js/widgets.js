import {element} from "./dom.js";
import {on, emit} from "./events.js";
import {online} from "./connection.js";
import {mentionsMe, personHTML} from "./people.js";
import {highlightNomsu} from "./lib/nomsu.js";
import {formatMessage, formatInline} from "./format.js";
import {withDisplayText} from "./refs.js";

// The widgets of a view. Panels, menus, and messages from the game show views (see the
// views in lib/kernel/views.lua). A view is a list of widgets, like {kind: "text", text},
// and the page shows them in order. Consecutive widgets of a grouped kind go in one
// element, like the rows of a table or a bar of buttons. Each kind has an entry in
// WIDGETS. The entry's show(widget) makes the widget's element. The entry's `group`, if
// any, names the kind of element that the widget goes in (see GROUPS). A widget whose
// kind has `starts` starts a new group, like a header starts a new table.
const isText = (v) => typeof v === "string";
const cells = (w) => Array.isArray(w.cells) ? w.cells : [];

function tableRow(tag, values) {
  const tr = element("tr");
  tr.append(...values.map((value) => {
    const cell = element(tag);
    if (tag === "th") cell.scope = "col";
    if (isText(value)) cell.append(...formatInline(value));
    return cell;
  }));
  return tr;
}

// A button runs its code as if you'd typed it, puts its text in the editor, or opens the
// proposal editor. Hovering over a button that runs code or puts text in the editor shows
// the code or text. Buttons that run code or put text in the editor are enabled only
// while the page is online (see initWidgets). A button that the widget disables can't be
// clicked, even while the page is online. Hovering over the disabled button's wrapper
// shows the reason, if the widget gives one. The reason goes on the wrapper because some
// browsers don't show the titles of disabled buttons.
function button(w) {
  if (w.disabled === true) {
    const node = element("button", "unavailable", isText(w.label) ? w.label : "");
    node.type = "button";
    node.disabled = true;
    const box = element("span", "unavailable-button");
    if (isText(w.reason)) box.title = w.reason;
    box.append(node);
    return box;
  }
  if (w.opens === "proposal editor") {
    const node = element("button", "opens", isText(w.label) ? w.label : "Propose");
    node.type = "button";
    const fields = [w.proposal_title, w.proposal_description, w.proposal_code];
    const draft = fields.some(isText)
      ? {title: w.proposal_title, description: w.proposal_description, code: w.proposal_code} : null;
    node.addEventListener("click", () => emit("open proposal editor", draft));
    return node;
  }
  const runs = isText(w.run), text = runs ? w.run : w.fill;
  if (!isText(text)) return null;
  const node = element("button", runs ? "run" : "fill", isText(w.label) ? w.label : text);
  node.type = "button";
  node.disabled = !online;
  node.dataset.needsConnection = "";
  node.title = text;
  node.addEventListener("click", () => emit(runs ? "run code" : "edit code", text));
  return node;
}

// Highlighted code as a list of HTML lines. The highlighting is all spans.
// highlightedLines closes the spans that are open at the end of a line and opens them
// again on the next line.
function highlightedLines(code) {
  const lines = [""], open = [];
  for (const [token] of highlightNomsu(code, {personHTML}).matchAll(/<span\b[^>]*>|<\/span>|\n|[^<\n]+/g)) {
    if (token === "\n") {
      lines[lines.length - 1] += "</span>".repeat(open.length);
      lines.push(open.join(""));
      continue;
    }
    if (token === "</span>") open.pop();
    else if (token.startsWith("<span")) open.push(token);
    lines[lines.length - 1] += token;
  }
  return lines;
}

// How one list, like a text's lines, becomes another list, by their longest common
// subsequence. The result is a list of [kind, index]. The kind is "same" for an item in
// both lists, with the item's index in b. The kind is "del" for an item only in a, and
// "ins" for an item only in b. Removed items come before the ones that replace them.
function diff(a, b) {
  const longest = Array.from({length: a.length + 1}, () => new Array(b.length + 1).fill(0));
  for (let i = a.length - 1; i >= 0; i--) {
    for (let j = b.length - 1; j >= 0; j--) {
      longest[i][j] = a[i] === b[j] ? longest[i + 1][j + 1] + 1 : Math.max(longest[i + 1][j], longest[i][j + 1]);
    }
  }
  const out = [];
  let i = 0, j = 0;
  while (i < a.length || j < b.length) {
    if (i < a.length && j < b.length && a[i] === b[j]) { out.push(["same", j]); i++; j++; }
    else if (i < a.length && (j === b.length || longest[i + 1][j] >= longest[i][j + 1])) out.push(["del", i++]);
    else out.push(["ins", j++]);
  }
  return out;
}

// A line of code. A blank line holds a line break, so the line keeps its height and a copy
// of the line is empty.
const codeLine = (html, kind) => {
  const line = element("div", kind ? `line ${kind}` : "line");
  line.innerHTML = html || "<br>";
  return line;
};

// The tokens that wordChanges compares lines by. A token is a word, a run of spaces, or
// another character.
const tokensOf = (line) => line.match(/\s+|[\w$'\u0080-\uFFFF]+|[^]/g) || [];

// The differences between a line and the line that replaces it, or null if they have too
// little in common for word changes to help. The result has a list of [start, stop]
// character ranges for each line. Each range is text that the other line doesn't have.
// Changes with only spaces between them form one range.
function wordChanges(a, b) {
  const tokens = [tokensOf(a), tokensOf(b)], ranges = [[], []];
  // Where each token starts in its line
  const starts = tokens.map((list) => {
    const at = [0];
    for (const t of list) at.push(at[at.length - 1] + t.length);
    return at;
  });
  let same = 0;
  for (const [kind, i] of diff(...tokens)) {
    const side = kind === "del" ? 0 : 1, token = tokens[side][i];
    if (!token.trim()) continue;
    if (kind === "same") { same++; continue; }
    const text = side ? b : a, list = ranges[side], last = list[list.length - 1], start = starts[side][i];
    if (last && !text.slice(last[1], start).trim()) last[1] = start + token.length;
    else list.push([start, start + token.length]);
  }
  const words = tokens.map((list) => list.filter((t) => t.trim()).length);
  return same * 2 >= Math.max(...words) ? ranges : null;
}

// Mark some character ranges of a line of code (see wordChanges). The line's highlighting
// can split a range. markRanges only marks the line if it shows exactly `text`.
function markRanges(line, text, ranges) {
  if (line.textContent !== text) return;
  const walker = document.createTreeWalker(line, NodeFilter.SHOW_TEXT), nodes = [];
  while (walker.nextNode()) nodes.push(walker.currentNode);
  let at = 0;
  for (const node of nodes) {
    const from = at;
    at += node.length;
    for (const [start, stop] of [...ranges].reverse()) {
      const s = Math.max(start, from) - from, e = Math.min(stop, at) - from;
      if (s >= e) continue;
      const middle = node.splitText(s);
      middle.splitText(e - s);
      middle.replaceWith(element("mark", null, middle.data));
    }
  }
}

// The note before a change that replaces nothing. Code that only runs once has its own note.
const addedNote = (w) => w.once ? "Runs once, as the code is enacted:" : "Adds:";

// A part of some code, shown as its change to the rules (see Sandbox:changes). The change
// shows the lines that the part replaces, the new lines, and the rule that has the
// replaced lines. `amends` says whether the part is a new version of that rule. A new
// part shows its lines as added lines. A note says which kind of change the lines are. A
// new part after another new part with the same note has no note of its own. `prev` is the
// change before this one in the same block of code, if there is one. Consecutive changes
// form one block of code, so change() keeps the blank lines before a part.
function change(w, prev) {
  if (!isText(w.code)) return null;
  const node = element("div", "change"), sep = w.code.match(/^\s*/)[0], code = w.code.slice(sep.length);
  const blank = Math.max(0, sep.split("\n").length - 2);
  for (let i = 0; i < blank; i++) node.append(codeLine(""));
  const lines = highlightedLines(code), newText = code.split("\n");
  const old = isText(w.old) ? highlightedLines(w.old) : [], oldText = isText(w.old) ? w.old.split("\n") : [];
  let text, rows;
  if (isText(w.old)) {
    text = Number.isInteger(w.rule) ? (w.amends ? `Changes (Rule ${w.rule}):` : `Replaces what's in (Rule ${w.rule}):`)
      : "Replaces:";
    rows = diff(oldText, newText).map(([kind, i]) => ({kind, i}));
  } else {
    const continues = prev && prev.kind === "change" && !isText(prev.old) && addedNote(prev) === addedNote(w);
    text = continues ? null : addedNote(w);
    rows = newText.map((_, i) => ({kind: "ins", i}));
  }
  for (const row of rows) {
    row.node = codeLine(row.kind === "del" ? old[row.i] : lines[row.i], row.kind === "same" ? null : row.kind);
  }
  // A run of removed lines followed by added lines counts as changed lines. Compare the
  // removed and added lines in pairs, word by word.
  for (let k = 0; k < rows.length; k++) {
    if (rows[k].kind !== "del" || (k > 0 && rows[k - 1].kind === "del")) continue;
    let ins = k;
    while (ins < rows.length && rows[ins].kind === "del") ins++;
    for (let p = 0; k + p < ins && ins + p < rows.length && rows[ins + p].kind === "ins"; p++) {
      const gone = rows[k + p], come = rows[ins + p];
      const ranges = wordChanges(oldText[gone.i], newText[come.i]);
      if (!ranges) continue;
      markRanges(gone.node, oldText[gone.i], ranges[0]);
      markRanges(come.node, newText[come.i], ranges[1]);
    }
  }
  // Each line starts with its sign from the diff format. The signs are hidden, but copies
  // of the lines include them. markRanges needs the lines without signs.
  for (const row of rows) {
    const sign = element("span", "sign", {del: "-", ins: "+"}[row.kind] || " ");
    sign.setAttribute("aria-hidden", "true");
    row.node.prepend(sign);
  }
  if (text) {
    const note = element("div", "change-note");
    note.append(...formatInline(text));
    node.append(note);
  }
  node.append(...rows.map((row) => row.node));
  return node;
}

// The kinds of widgets, by name. rules.js adds the "rule" widget (see defineWidget).
const WIDGETS = {
  text: {show: (w) => {
    if (!isText(w.text)) return null;
    const node = element("div", "text");
    node.append(formatMessage(w.text));
    return node;
  }},
  heading: {show: (w) => {
    if (!isText(w.text)) return null;
    const node = element("div", "heading");
    node.append(...formatInline(w.text));
    return node;
  }},
  code: {show: (w) => {
    if (!isText(w.code)) return null;
    const pre = element("pre", "code");
    pre.innerHTML = highlightNomsu(w.code, {personHTML});
    return pre;
  }},
  change: {group: "changes", show: change},
  header: {group: "table", starts: true, show: (w) => tableRow("th", cells(w))},
  row: {group: "table", show: (w) => {
    const tr = tableRow("td", cells(w));
    if (cells(w).some((c) => isText(c) && mentionsMe(c))) tr.className = "me";
    return tr;
  }},
  bar: {group: "bars", show: bar},
  button: {group: "buttons", show: button},
  // A collapsed section, with its summary and its own widgets
  details: {show: (w) => {
    if (!isText(w.summary) || !Array.isArray(w.parts)) return null;
    const node = element("details", "details"), summary = element("summary");
    summary.append(...formatInline(w.summary));
    const body = element("div", "widgets");
    body.append(...widgetElements(w.parts));
    node.append(summary, body);
    return node;
  }},
};

// A bar fills the part of its track that the count is of the total. The bar has the count
// and the percentage as text, so that a theme can show either one. The bar is a meter for
// screen readers. A meter's value can't be more than its maximum, so a count over the
// total reads as the total. The bar's meaning, like "yes", goes in data-meaning, and the
// theme colors the bar by its meaning.
function bar(w) {
  if (!isText(w.label) || !Number.isFinite(w.count) || !Number.isFinite(w.total)) return null;
  const fraction = w.total > 0 ? Math.min(1, Math.max(0, w.count / w.total)) : 0;
  const node = element("div", "bar");
  node.setAttribute("role", "meter");
  node.setAttribute("aria-label", withDisplayText(w.label));
  node.setAttribute("aria-valuemin", 0);
  node.setAttribute("aria-valuemax", w.total);
  node.setAttribute("aria-valuenow", Math.min(w.count, w.total));
  node.style.setProperty("--fraction", fraction);
  if (isText(w.meaning)) node.dataset.meaning = w.meaning;
  const track = element("span", "bar-track"), fill = element("span", "bar-fill");
  track.append(fill);
  const label = element("span", "bar-label");
  label.append(...formatInline(w.label));
  node.append(label, track,
              element("span", "bar-count", String(w.count)),
              element("span", "bar-percent", Math.round(fraction * 100) + "%"));
  return node;
}

// The elements that grouped widgets go in
// Add a kind of widget. The format of `kind` is {show, group, starts}, like the kinds in
// WIDGETS.
export function defineWidget(name, kind) {
  WIDGETS[name] = kind;
}

const GROUPS = {
  bars: () => element("div", "bars"),
  table: () => element("table"),
  buttons: () => element("div", "buttons"),
  changes: () => element("pre", "code changes"),
};

// A view's widgets as a list of elements. A widget that the page can't show, like a
// widget of an unknown kind, shows a problem instead.
export function widgetElements(parts) {
  const out = [];
  let group = null;
  for (const w of Array.isArray(parts) ? parts : []) {
    const kind = w && typeof w === "object" && Object.hasOwn(WIDGETS, w.kind) ? WIDGETS[w.kind] : null;
    const node = kind && kind.show(w, group && group.kind === kind.group ? group.last : undefined);
    if (!node) {
      group = null;
      out.push(element("div", "problem", "This shows something that this page can't show."));
      continue;
    }
    if (!kind.group) {
      group = null;
      out.push(node);
      continue;
    }
    if (!group || group.kind !== kind.group || (kind.starts && group.node.childElementCount)) {
      group = {kind: kind.group, node: GROUPS[kind.group]()};
      out.push(group.node);
    }
    group.node.append(node);
    group.last = w;
  }
  return out;
}

export function initWidgets() {
  const enable = (enabled) => document.querySelectorAll("button[data-needs-connection]").forEach((b) => b.disabled = !enabled);
  on("welcome", () => enable(true));
  on("closed", () => enable(false));
}
