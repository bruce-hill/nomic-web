import {$, element, selectedByDrag} from "./dom.js";
import {highlightNomsu} from "./nomsu.js";
import {indexesOfBytes, rangeOfBytes, rangeOfIndexes} from "./bytes.js";
import {showPage, page} from "./sidebar.js";
import {proposeEdit} from "./input.js";
import {nameNode} from "./people.js";

// Where a rule came from: the game started with it, or someone proposed it, or it was
// enacted some other way
function ruleOrigin(number, author, starting) {
  const origin = element("div", "rule-origin", `Rule ${number} · `);
  if (number <= starting) origin.append("Starting rule");
  else if (author) origin.append("Proposed by ", nameNode(author, "rule-author"));
  else origin.append("Enacted during the game");
  return origin;
}

// The rules as they were last shown, with who proposed each one, and how many the game
// started with, for showing one in a view (see ruleView)
let shown = {rules: [], authors: [], starting: 0};

// The rules, where `authors` has the ID of who proposed each one (or false), the first
// `starting` of them are the ones the game started with, `links` has a list of [start,
// stop, rule, action_start, action_stop, defined_start, defined_stop] for each, which are
// the actions' words that link to where a rule defines them, and the actions they're in,
// as byte offsets, and `replaced` has a list of [start, stop] for each, its definitions
// that have been replaced since, and `editable` has a list of [start, stop] for each, its
// definitions that are still in force
export function showRules(rules, authors, starting, links, replaced, editable) {
  shown = {rules, authors, starting};
  const list = $("rule-list"), grew = list.children.length && rules.length > list.children.length;
  list.replaceChildren(...rules.map((rule, i) => {
    const item = element("li"), pre = element("pre");
    item.append(ruleOrigin(i + 1, authors[i], starting), pre);
    pre.id = `rule-${i + 1}`;
    const at = indexesOfBytes(rule), linked = new Map();
    for (const [start, stop, number, actionStart, actionStop, ...defined] of links[i] || []) {
      if (at.has(start) && at.has(stop))
        linked.set(at.get(start), {stop: at.get(stop), rule: number, action: [actionStart, actionStop],
                                   defined: defined.length === 2 && defined});
    }
    pre.innerHTML = highlightNomsu(rule, {links: linked});
    for (const [start, stop] of replaced[i] || []) collapse(pre, rule, at.get(start), at.get(stop));
    for (const [start, stop] of editable[i] || []) addEdit(pre, rule, at.get(start), at.get(stop));
    return item;
  }));
  if (grew && page === "rules") $("rules").scrollTop = $("rules").scrollHeight;
}

// A rule as a view shows it (see the rule widget in widgets.js): where it came from, its
// code, and a button that goes to it on the rules page
export function ruleView(number) {
  const rule = shown.rules[number - 1];
  if (rule === undefined) return element("div", "menu-note", `There's no rule ${number}.`);
  const view = element("div", "rule-view"), pre = element("pre", "code");
  pre.innerHTML = highlightNomsu(rule);
  const buttons = element("div", "buttons"), go = element("button", "fill", "Go to definition");
  go.type = "button";
  go.addEventListener("click", () => showRule(number));
  buttons.append(go);
  view.append(ruleOrigin(number, shown.authors[number - 1], shown.starting), pre, buttons);
  return view;
}

// Collapse the text from `from` to `to` (indexes in `text`, which `pre` shows) to its first
// line, which shows the rest when clicked. The text stays in order, so byte offsets still
// work, but the line breaks after the first line and the last are hidden, since the
// details element is a block and they'd leave blank lines.
function collapse(pre, text, from, to) {
  if (from === undefined || to === undefined) return;
  if (text[to] === "\n") to++;
  const whole = rangeOfIndexes(pre, from, to);
  if (!whole) return;
  const details = element("details", "replaced"), summary = element("summary"), rest = element("span");
  rest.append(whole.extractContents());
  const lineEnd = text.indexOf("\n", from);
  summary.append(rangeOfIndexes(rest, 0, (lineEnd < 0 || lineEnd >= to ? to : lineEnd) - from).extractContents());
  if (rest.textContent.startsWith("\n")) {
    const lineBreak = element("span");
    lineBreak.hidden = true;
    lineBreak.append(rangeOfIndexes(rest, 0, 1).extractContents());
    rest.prepend(lineBreak);
  }
  details.append(summary, ...rest.childNodes);
  whole.insertNode(details);
}

// A button at the start of a definition (from `from` to `to`, indexes in `text`, which
// `pre` shows) that proposes it again, to be changed. Its label comes from CSS, so it
// adds no text and byte offsets still work.
function addEdit(pre, text, from, to) {
  if (from === undefined || to === undefined || from >= to) return;
  // Where its first character starts, rather than where the text before it ends, which
  // could be in a collapsed definition before it
  const at = rangeOfIndexes(pre, from, from + 1);
  if (!at) return;
  at.collapse(true);
  const edit = element("button", "rule-edit");
  edit.type = "button";
  edit.title = "Propose a change to this";
  edit.setAttribute("aria-label", "Edit");
  edit.addEventListener("click", (e) => {
    // It can be in an action's word, which shouldn't go to its definition too
    e.stopPropagation();
    proposeEdit(text.slice(from, to));
  });
  at.insertNode(edit);
}

// Show a rule, or if `defined` is the [start, stop] of something in it (as byte offsets),
// show that
let flashed = null;
export function showRule(number, defined) {
  const pre = $(`rule-${number}`);
  if (!pre) return;
  showPage("rules");
  const range = defined && rangeOfBytes(pre, ...defined);
  // What it goes to might be collapsed
  for (let d = range && range.startContainer.parentElement.closest("details"); d; d = d.parentElement.closest("details"))
    d.open = true;
  clearTimeout(flashed);
  const behavior = matchMedia("(prefers-reduced-motion: reduce)").matches ? "auto" : "smooth";
  if (range && window.CSS && CSS.highlights) {
    const box = $("rules"), top = range.getBoundingClientRect().top - box.getBoundingClientRect().top;
    box.scrollBy({top: top - box.clientHeight / 3, behavior});
    CSS.highlights.set("defined", new Highlight(range));
    flashed = setTimeout(() => CSS.highlights.delete("defined"), 1500);
  } else {
    pre.scrollIntoView({block: "nearest", behavior});
    pre.classList.add("flash");
    flashed = setTimeout(() => pre.classList.remove("flash"), 1500);
  }
}

// Words of actions in the rules go to where they're defined
export function initRules() {
  $("rule-list").addEventListener("click", (e) => {
    const def = e.target.closest(".def");
    if (!def || selectedByDrag(e)) return;
    const [start, stop] = def.dataset.defined.split(",").map(Number);
    showRule(Number(def.dataset.rule), def.dataset.defined ? [start, stop] : null);
  });
  // Pointing at an action's word highlights the whole action, with its arguments
  $("rule-list").addEventListener("mouseover", (e) => {
    const def = e.target.closest(".def");
    if (!def || !window.CSS || !CSS.highlights) return;
    const range = rangeOfBytes(def.closest("pre"), ...def.dataset.action.split(",").map(Number));
    if (range) CSS.highlights.set("action", new Highlight(range));
  });
  $("rule-list").addEventListener("mouseout", (e) => {
    if (e.target.closest(".def") && window.CSS && CSS.highlights) CSS.highlights.delete("action");
  });
}
