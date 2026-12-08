import {autoGrow, element, tabKeys, tabStops} from "./dom.js";
import {on, emit} from "./events.js";
import {online, send} from "./connection.js";
import {mentionsMe, personHTML, isOnline, nameOf, fullNameOf, avatarNode, nameNode, hueOf, myId} from "./people.js";
import {highlightNomsu, nomsuText} from "./lib/nomsu.js";
import {formatMessage, formatInline, relativeTime} from "./format.js";
import {withDisplayText, displayText} from "./refs.js";
import {referencesIn} from "./lib/references.js";
import {pageAddress} from "./address.js";
import {reconcile} from "./lib/reconcile.js";

// The widgets of a view. Panels, menus, and messages from the game show views (see the
// views in lib/kernel/views.lua). A view is a list of widgets, like {kind: "text", text},
// and the page shows them in order. Consecutive widgets of a grouped kind go in one
// element, like the rows of a table or a bar of buttons. Each kind has an entry in
// WIDGETS. The entry's show(widget) makes the widget's element. The entry's `group`, if
// any, names the kind of element that the widget goes in (see GROUPS). A widget whose
// kind has `starts` starts a new group, like a header starts a new table.
const isText = (v) => typeof v === "string";
const cells = (w) => Array.isArray(w.cells) ? w.cells : [];

const tableRow = (tag, values) => element("tr", null, values.map((value) =>
  element(tag, null, isText(value) ? formatInline(value) : [], tag === "th" ? {scope: "col"} : {})));

// The classes of a button, with the widget's style as the class "style-" and the style's
// name (see the button's style in KERNEL.md). The class has a prefix, so a style can't
// be the name of one of the page's own classes.
const styled = (cls, w) => isText(w.class) && /^[a-z][a-z0-9-]*$/.test(w.class) ? `${cls} style-${w.class}` : cls;

// A button runs its code as if you'd typed it, or opens the proposal editor. Hovering over
// a button that runs code shows the code. Buttons that run code are enabled only while the
// page is online (see initWidgets). A button that the widget disables can't be
// clicked, even while the page is online. Hovering over the disabled button's wrapper
// shows the reason, if the widget gives one. The reason goes on the wrapper because some
// browsers don't show the titles of disabled buttons.
function button(w) {
  if (w.disabled === true) {
    const node = element("button", "unavailable", isText(w.label) ? w.label : "", {disabled: true});
    return element("span", "unavailable-button", [node], isText(w.reason) ? {title: w.reason} : {});
  }
  if (w.opens === "proposal editor") {
    const fields = [w.proposal_title, w.proposal_description, w.proposal_code];
    const draft = fields.some(isText)
      ? {title: w.proposal_title, description: w.proposal_description, code: w.proposal_code} : null;
    return element("button", "opens", isText(w.label) ? w.label : "Propose",
      {onclick: () => emit("open proposal editor", draft)});
  }
  if (!isText(w.run)) return null;
  return element("button", styled("run", w), isText(w.label) ? w.label : w.run, {
    disabled: !online, title: w.run, dataset: {needsConnection: ""},
    onclick: () => emit("run code", w.run),
  });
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
const codeLine = (html, kind) => element("div", kind ? `line ${kind}` : "line", {innerHTML: html || "<br>"});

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
const addedNote = (w) => w.once ? "Runs once, as the code is enacted:" : "Adds to the rules:";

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
    row.node.prepend(element("span", "sign", {del: "-", ins: "+"}[row.kind] || " ", {"aria-hidden": "true"}));
  }
  if (text) node.append(element("div", "change-note", formatInline(text)));
  node.append(...rows.map((row) => row.node));
  return node;
}

// The text of a link, with each reference as plain text (see displayText). A person's
// name is a .person-name span, so the name changes when the person's profile comes (see
// setPeople in people.js).
function linkText(text) {
  const nodes = [];
  let at = 0;
  for (const ref of referencesIn(text)) {
    nodes.push(text.slice(at, ref.index));
    if (ref.kind === "Person" && typeof ref.args[0] === "string") {
      nodes.push("@", element("span", "person-name", fullNameOf(ref.args[0]), {dataset: {id: ref.args[0]}}));
    } else {
      nodes.push(displayText(ref));
    }
    at = ref.index + ref.length;
  }
  nodes.push(text.slice(at));
  return nodes;
}

// The kinds of widgets, by name. rules.js adds the "rule" widget (see defineWidget).
const WIDGETS = {
  text: {show: (w) => isText(w.text) ? element("div", "text", [formatMessage(w.text)]) : null},
  heading: {show: (w) => isText(w.text) ? element("div", "heading", formatInline(w.text)) : null},
  code: {show: (w) => isText(w.code) ? element("pre", "code", {innerHTML: highlightNomsu(w.code, {personHTML})})
    : null},
  change: {group: "changes", show: change},
  header: {group: "table", starts: true, show: (w) => tableRow("th", cells(w))},
  row: {group: "table", show: (w) => {
    const tr = tableRow("td", cells(w));
    if (cells(w).some((c) => isText(c) && mentionsMe(c))) tr.className = "me";
    return tr;
  }},
  bar: {group: "bars", show: bar},
  button: {group: "buttons", show: button},
  input: {show: input},
  message: {show: message},
  // A link to a reference's page. The link's text shows its references as plain text,
  // since a reference's pill can't go inside a link.
  link: {show: (w) => isText(w.text) && isText(w.reference)
    ? element("a", "page-link", linkText(w.text), {href: pageAddress(w.reference)}) : null},
  // A redirect goes to another page when it's on a page (see showMenu in menus.js). It
  // shows nothing.
  redirect: {show: () => null},
  // Consecutive tabs form one bar, and the page shows one tab at a time (see GROUPS)
  tab: {group: "tabs", show: (w) => isText(w.label) && Array.isArray(w.parts)
    ? element("div", "tab", widgetElements(w.parts), {dataset: {label: w.label}}) : null},
  stack: {show: (w) => Array.isArray(w.parts) ? element("div", "stack", widgetElements(w.parts)) : null},
  list: {show: (w) => Array.isArray(w.parts) ? pagedList(w.parts) : null},
  presence: {show: (w) => isText(w.person) ? element("span", isOnline(w.person) ? "presence online" : "presence", {
    dataset: {person: w.person}, title: `Whether ${nameOf(w.person)} is online`}) : null},
  // A collapsed section, with its summary and its own widgets
  details: {show: (w) => {
    if (!isText(w.summary) || !Array.isArray(w.parts)) return null;
    return element("details", "details",
      [element("summary", null, formatInline(w.summary)), element("div", "widgets", widgetElements(w.parts))]);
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
  const node = element("div", "bar", {
    role: "meter",
    "aria-label": withDisplayText(w.label),
    "aria-valuemin": 0,
    "aria-valuemax": w.total,
    "aria-valuenow": Math.min(w.count, w.total),
  });
  node.style.setProperty("--fraction", fraction);
  if (isText(w.meaning)) node.dataset.meaning = w.meaning;
  node.append(element("span", "bar-label", formatInline(w.label)),
              element("span", "bar-track", [element("span", "bar-fill")]),
              element("span", "bar-count", String(w.count)),
              element("span", "bar-percent", Math.round(fraction * 100) + "%"));
  return node;
}

// A text input with a button. The button runs the widget's code with the typed text, as a
// text literal, in place of (the typed text). Like a button that runs code, the input's
// button works only while the page is online. The box keeps the text if the page can't
// send the code.
function input(w) {
  if (!isText(w.label) || !isText(w.placeholder) || !isText(w.run)) return null;
  // With a mouse, Enter sends the text. On a touch screen, the keyboard's Enter key starts a
  // new line, and the button sends the text.
  const enterSends = matchMedia("(pointer: fine)").matches;
  const box = element("textarea", "input-text", {rows: 1, "aria-label": w.placeholder || w.label, placeholder: w.placeholder,
    enterkeyhint: enterSends ? "send" : "enter"});
  const fit = autoGrow(box);
  const submit = element("button", styled("run", w), w.label, {type: "submit", disabled: !online, title: w.run,
    dataset: {needsConnection: ""}});
  const form = element("form", styled("input", w), [box, submit], {onsubmit: (e) => {
    e.preventDefault();
    if (!box.value.trim()) return;
    if (send(w.run.replaceAll("(the typed text)", () => nomsuText(box.value)))) { box.value = ""; fit(); }
  }});
  // Pressing the button while the box has focus leaves the focus in the box, so the
  // on-screen keyboard stays open for the next message.
  submit.addEventListener("mousedown", (e) => { if (document.activeElement === box) e.preventDefault(); });
  // Shift+Enter starts a new line
  box.addEventListener("keydown", (e) => {
    if (!enterSends || e.key !== "Enter" || e.shiftKey || e.isComposing) return;
    e.preventDefault();
    if (!submit.disabled) form.requestSubmit();
  });
  return form;
}

// A message, with the sender's picture, the sender's name and the time. A message from the
// game has no sender. The message's time and the message's "⋯" button open the message's
// menu (see initMenus in menus.js). A message starts with the picture in the gutter and a head with the name and
// the time, like a row of the log (see rowFrame in log.js). joinMessages changes the
// message's elements when the message continues the sender's last message. The viewer's own
// messages have the class "mine".
function message(w) {
  if (!isText(w.reference) || !Number.isFinite(w.time) || !Array.isArray(w.parts)) return null;
  const from = isText(w.from) ? w.from : null;
  const time = (raw, short = false) => {
    const node = relativeTime(w.time, raw, short);
    node.classList.add("opens-menu");
    Object.assign(node, {tabIndex: 0, role: "button"});
    node.setAttribute("aria-haspopup", "dialog");
    node.dataset.ref = w.reference;
    return node;
  };
  const avatar = from ? avatarNode(from) : element("span", "avatar", "N", {"aria-hidden": "true"});
  const name = from ? nameNode(from, "name") : element("span", "name", "The game");
  const head = element("div", "head", [name, time(w.reference)]), gutter = element("div", "gutter", [avatar]);
  const body = element("div", "body", [head, element("div", "widgets", widgetElements(w.parts))]);
  // The button that opens the message's menu, like the time
  const actions = element("button", "message-actions opens-menu", "⋯", {type: "button", title: "Actions",
    "aria-label": "More actions", "aria-haspopup": "dialog", dataset: {ref: w.reference}});
  const row = element("div", from ? "row message first" : "row message game first", [gutter, body, actions],
    {dataset: {from: from || "", time: String(w.time)}});
  if (from) row.style.setProperty("--hue", hueOf(from));
  if (from && from === myId) row.classList.add("mine");
  row.joins = (joins) => {
    if (joins === !row.classList.contains("first")) return;
    row.classList.toggle("first", !joins);
    if (joins) head.remove();
    else body.prepend(head);
    gutter.replaceChildren(joins ? time(w.reference, true) : avatar);
  };
  return row;
}

// Join each message to the message before it when one sender sent both within a few
// minutes. A joined message has no picture and no head, and the message's time is in the
// gutter.
const JOIN_SECONDS = 5 * 60;
function joinMessages(nodes) {
  let prev = null;
  for (const node of nodes) {
    const current = node.joins ? node : null;
    if (current) {
      current.joins(Boolean(prev && current.dataset.from === prev.dataset.from
        && Number(current.dataset.time) - Number(prev.dataset.time) < JOIN_SECONDS));
    }
    prev = current;
  }
}

// A list of widgets that shows its last LIST_PAGE blocks (see blocks), with a button that
// shows LIST_PAGE more. list.showParts(parts) changes the list's widgets. The list keeps
// the blocks that it shows and the number of pages that it shows.
const LIST_PAGE = 20;
function pagedList(parts) {
  // A log, so screen readers announce a reply that arrives on a post's page
  const items = element("div", "list-items", {role: "log"});
  const more = element("button", "list-more", "Show earlier", {type: "button", onclick: () => {
    shown += LIST_PAGE;
    show();
  }});
  const list = element("div", "list", [more, items]);
  let shown = LIST_PAGE, all = [];
  function show() {
    patchBlocks(items, all.slice(-shown));
    more.hidden = all.length <= shown;
  }
  list.showParts = (parts) => {
    all = blocks(parts);
    show();
  };
  list.showParts(parts);
  return list;
}

// A bar of tabs for the tabs in a group, with the first tab shown
let tabGroups = 0;
function arrangeTabs(node) {
  const tabs = [...node.children], group = ++tabGroups;
  const select = (chosen) => {
    tabs.forEach((tab, i) => {
      tab.hidden = tab !== chosen;
      bar.children[i].setAttribute("aria-selected", String(tab === chosen));
    });
    tabStops(bar);
  };
  const bar = element("div", "tab-bar", tabs.map((tab, i) => {
    tab.id = `tab-panel-${group}-${i}`;
    tab.setAttribute("role", "tabpanel");
    tab.setAttribute("aria-labelledby", `tab-${group}-${i}`);
    return element("button", null, tab.dataset.label,
      {type: "button", role: "tab", id: `tab-${group}-${i}`, "aria-controls": tab.id, onclick: () => select(tab)});
  }), {role: "tablist"});
  tabKeys(bar);
  node.prepend(bar);
  select(tabs[0]);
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
  tabs: () => element("div", "tabs"),
};

// Mark the columns of a table whose cells are all numbers with the class "number", so the
// numbers line up on the right
function markNumberColumns(table) {
  const rows = [...table.rows];
  const body = rows.filter((row) => row.cells[0] && row.cells[0].tagName === "TD");
  if (!body.length) return;
  const isNumber = (cell) => /^-?\d+(\.\d+)?$/.test(cell.textContent.trim());
  const columns = Math.max(...rows.map((row) => row.cells.length));
  for (let i = 0; i < columns; i++) {
    if (!body.every((row) => row.cells[i] && isNumber(row.cells[i]))) continue;
    for (const row of rows) if (row.cells[i]) row.cells[i].classList.add("number");
  }
}

// What happens to a group's element once it has all of its widgets
const FINISH = {tabs: arrangeTabs, table: markNumberColumns};

// A view's widgets as a list of elements. A widget that the page can't show, like a
// widget of an unknown kind, shows a problem instead.
export function widgetElements(parts) {
  const out = [], groups = [];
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
      groups.push(group);
      out.push(group.node);
    }
    group.node.append(node);
    group.last = w;
  }
  for (const done of groups) if (FINISH[done.kind]) FINISH[done.kind](done.node);
  joinMessages(out);
  return out;
}

// The blocks of a view: each widget on its own, or a run of widgets that go in one group,
// like the rows of a table (see widgetElements). The format of a block is {group, parts}.
function blocks(parts) {
  const out = [];
  let last = null;
  for (const w of Array.isArray(parts) ? parts : []) {
    const kind = w && typeof w === "object" && Object.hasOwn(WIDGETS, w.kind) ? WIDGETS[w.kind] : null;
    const group = kind && kind.group;
    if (group && last && last.group === group && !kind.starts) {
      last.parts.push(w);
      continue;
    }
    last = {group, parts: [w]};
    out.push(last);
  }
  return out;
}

// Change a container's children into the elements for some items, and keep the elements
// of the items that didn't change (see lib/reconcile.js). So an unchanged widget keeps
// its focus, its scroll position and the text that someone is typing in it. key(item) is
// the item's key, and make(item) makes the item's element. A key is the item as JSON
// unless the item has a `key`. update(node, old, item), if given, changes the element of an
// item whose key stayed and whose item changed, and returns the element. Without `update`,
// the item gets a new element. If other code changed the container's children, the
// container starts again with new elements.
export function patchChildren(container, items, make, key = (item) => item && item.key !== undefined
  ? item.key : JSON.stringify(item), update = undefined) {
  const shown = container.shownItems;
  if (!shown || shown.length !== container.childNodes.length || shown.some((s) => s.node.parentNode !== container)) {
    container.replaceChildren();
    container.shownItems = null;
  }
  container.shownItems = reconcile(container.shownItems || [], items, {
    keyOf: key,
    create: make,
    update,
    insert: (node, before) => container.insertBefore(node, before),
    remove: (node) => node.remove(),
  });
}

// A block's element. A block of a group has more than one element when one of its
// widgets shows a problem, and then the elements go in a wrapper.
function blockElement(block) {
  const nodes = widgetElements(block.parts);
  return nodes.length === 1 ? nodes[0] : element("div", "widget-block", nodes);
}

// A block's key. A list's key is the same as the list's items change, so the list keeps
// its element (see pagedList).
const blockKey = (block) => block.parts.map((w) => w && w.key !== undefined ? w.key
  : w && w.kind === "list" ? "list" : JSON.stringify(w)).join("\n");

// Change a container's children into the elements of some blocks
function patchBlocks(container, list) {
  patchChildren(container, list, blockElement, blockKey, (node, old, block) => {
    const w = block.parts[0];
    if (!node.showParts || block.parts.length !== 1 || !Array.isArray(w.parts)) return blockElement(block);
    node.showParts(w.parts);
    return node;
  });
  joinMessages(container.children);
}

// Change a container's children into a view's widgets, and keep the elements of the
// widgets that didn't change
export const patchWidgets = (container, parts) => patchBlocks(container, blocks(parts));

export function initWidgets() {
  const enable = (enabled) => document.querySelectorAll("button[data-needs-connection]").forEach((b) => b.disabled = !enabled);
  on("welcome", () => enable(true));
  on("closed", () => enable(false));
}
