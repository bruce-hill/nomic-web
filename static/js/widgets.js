import {$, element} from "./dom.js";
import {mentionsMe} from "./people.js";
import {highlightNomsu} from "./nomsu.js";
import {formatMessage, formatInline} from "./format.js";
import {run, editAgain} from "./input.js";
import {ruleView} from "./rules.js";

// The widgets of a view: what panels, menus and messages from the game show (see the views
// in lib/sandbox.lua). A view is a list of widgets, like {kind: "text", text}, which are
// shown in order. Widgets of a kind that's grouped go in one element while they're in a
// row, like the rows of a table, or a bar of buttons. Each kind is shown by its entry
// here: show(widget) makes its element, and group, if it has one, is the kind of element
// that it goes in (see GROUPS). One with `starts` starts a new group, like a header does a
// new table.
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

// A button runs its code as if you'd typed it, or puts its text in the editor, and it
// shows what it does when it's hovered. One that's disabled can't be clicked (even when
// other buttons are enabled again; see setStatus in main.js), and shows why, if it says,
// when what it's in is hovered (some browsers don't show the titles of disabled buttons).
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
  const runs = isText(w.run), text = runs ? w.run : w.fill;
  if (!isText(text)) return null;
  const node = element("button", runs ? "run" : "fill", isText(w.label) ? w.label : text);
  node.type = "button";
  node.disabled = $("send").disabled;
  node.title = text;
  node.addEventListener("click", () => runs ? run(text) : editAgain(text));
  return node;
}

// Highlighted code, as the HTML of each of its lines. The highlighting is all spans, and
// the ones that are open at the end of a line are closed there and opened again on the next.
function highlightedLines(code) {
  const lines = [""], open = [];
  for (const [token] of highlightNomsu(code).matchAll(/<span\b[^>]*>|<\/span>|\n|[^<\n]+/g)) {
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

// How one list (like a text's lines) becomes another, by their longest common subsequence: a
// list of [kind, index], where an item is in both ("same", by its index in b), only in a
// ("del") or only in b ("ins"). Items that go come before the ones that replace them.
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

const codeLine = (html, kind) => {
  const line = element("div", kind ? `line ${kind}` : "line");
  line.innerHTML = html || " ";
  return line;
};

// The words, spaces and other characters of a line, which lines are compared by
const tokensOf = (line) => line.match(/\s+|[\w$'\u0080-\uFFFF]+|[^]/g) || [];

// What differs between a line and the one that replaces it, as the [start, stop] character
// ranges of each that the other doesn't have, where changes with only spaces between them
// are one, or null if they have too little in common for that to help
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

// Mark some character ranges of a line of code (see wordChanges), which can be split by
// its highlighting, if what it shows is that text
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

// A part of some code, as what it would change in the rules (see Sandbox:changes): the
// lines that it replaces and the ones that replace them, with the rule they're in, or
// just its lines, if it's new. Changes in a row are one block of code, so the blank lines
// before a part are kept.
function change(w) {
  if (!isText(w.code)) return null;
  const node = element("div", "change"), sep = w.code.match(/^\s*/)[0], code = w.code.slice(sep.length);
  const blank = Math.max(0, sep.split("\n").length - 2);
  for (let i = 0; i < blank; i++) node.append(codeLine(""));
  const lines = highlightedLines(code);
  if (!isText(w.old)) {
    node.append(...lines.map((html) => codeLine(html)));
    return node;
  }
  const note = element("div", "change-note");
  note.append(...formatInline(Number.isInteger(w.rule) ? `Replaces what's in (Rule ${w.rule}):` : "Replaces:"));
  const old = highlightedLines(w.old), oldText = w.old.split("\n"), newText = code.split("\n");
  const rows = diff(oldText, newText).map(([kind, i]) =>
    ({kind, i, node: codeLine(kind === "del" ? old[i] : lines[i], kind === "same" ? null : kind)}));
  // Lines that go, then as many that come, are taken to be changed, in pairs, word by word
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
  node.append(note, ...rows.map((row) => row.node));
  return node;
}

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
    pre.innerHTML = highlightNomsu(w.code);
    return pre;
  }},
  rule: {show: (w) => Number.isInteger(w.number) ? ruleView(w.number) : null},
  change: {group: "changes", show: change},
  header: {group: "table", starts: true, show: (w) => tableRow("th", cells(w))},
  row: {group: "table", show: (w) => {
    const tr = tableRow("td", cells(w));
    if (cells(w).some((c) => isText(c) && mentionsMe(c))) tr.className = "me";
    return tr;
  }},
  button: {group: "buttons", show: button},
};

// The elements that grouped widgets go in
const GROUPS = {
  table: () => element("table"),
  buttons: () => element("div", "buttons"),
  changes: () => element("pre", "code changes"),
};

// A view's widgets, as a list of elements. A widget that can't be shown, like one of a kind
// that this page doesn't know, shows that.
export function widgetElements(parts) {
  const out = [];
  let group = null;
  for (const w of Array.isArray(parts) ? parts : []) {
    const kind = w && typeof w === "object" && Object.hasOwn(WIDGETS, w.kind) ? WIDGETS[w.kind] : null;
    const node = kind && kind.show(w);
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
  }
  return out;
}
