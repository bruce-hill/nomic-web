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
