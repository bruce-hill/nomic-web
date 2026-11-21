import {$, element, selectedByDrag, load, save} from "./dom.js";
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

// The words in a rule that link to where actions are defined, for highlightNomsu, from its
// `links` (see showRules), where `at` is from indexesOfBytes, for the part of it from byte
// `start` to `stop`
function linksIn(links, at, start, stop) {
  const linked = new Map(), from = at.get(start);
  for (const [s, e, number, actionStart, actionStop, ...defined] of links || []) {
    if (s >= start && e <= stop && at.has(s) && at.has(e))
      linked.set(at.get(s) - from, {stop: at.get(e) - from, rule: number, action: [actionStart, actionStop],
                                    defined: defined.length === 2 && defined});
  }
  return linked;
}

// Which way the rules show: "merged", as they are now (see Game:merged_rules), or
// "history", each rule as it was enacted
let mode = load("nomic-rules-mode") === "history" ? "history" : "merged", info = null;
const NOTES = {
  merged: "What's in force now, where it was first defined. A changed part is marked.",
  history: "Rules run in order, so later rules replace anything they redefine.",
};

// The rules, where `authors` has the ID of who proposed each one (or false), the first
// `starting` of them are the ones the game started with, `links` has a list of [start,
// stop, rule, action_start, action_stop, defined_start, defined_stop] for each, which are
// the actions' words that link to where a rule defines them, and the actions they're in,
// as byte offsets, `replaced` has a list of [start, stop] for each, its definitions
// that have been replaced since, `editable` has a list of [start, stop] for each, its
// definitions that are still in force, and `merged` is what to show for each, as they are
// now (see Game:merged_rules)
export function showRules(rules, authors, starting, links, replaced, editable, merged) {
  const grew = info && rules.length > info.rules.length;
  info = {rules, authors, starting, links, replaced, editable, merged};
  const place = page === "rules" && readingPlace();
  renderRules();
  if (place) keepPlace(place);
  // A new rule is pointed out, without moving away from what's being read
  if (grew) for (const part of partsOf(rules.length)) flash(part);
  // Rules shown in menus show what they are now
  for (const view of document.querySelectorAll("[data-rule-view]")) view.replaceWith(ruleView(Number(view.dataset.ruleView)));
}

// The parts of the rules (see mergedRule and ruleHistory) that are from a rule
const partsOf = (number) => [...document.querySelectorAll(`#rule-list .piece[data-rule="${number}"]`)];

// Where someone is reading on the rules page: the first part of the rules that shows at
// the top, as its rule and where in it the part starts, and how far down the page it is,
// or null
function readingPlace() {
  const top = $("rules").getBoundingClientRect().top;
  for (const part of document.querySelectorAll("#rule-list .piece")) {
    const box = part.getBoundingClientRect();
    if (box.bottom > top) return {rule: part.dataset.rule, start: part.dataset.start, y: box.top - top};
  }
  return null;
}

// Scroll so that the part of the rules at a reading place is where it was, if it still shows
function keepPlace(place) {
  const part = document.querySelector(`#rule-list .piece[data-rule="${place.rule}"][data-start="${place.start}"]`);
  if (!part) return;
  const top = $("rules").getBoundingClientRect().top;
  $("rules").scrollTop += part.getBoundingClientRect().top - top - place.y;
}

// Outline a part of the rules for a moment
const flashes = new WeakMap();
function flash(part) {
  part.classList.add("flash");
  clearTimeout(flashes.get(part));
  flashes.set(part, setTimeout(() => part.classList.remove("flash"), 1500));
}

function renderRules() {
  for (const b of document.querySelectorAll("#rules-mode button")) b.setAttribute("aria-pressed", b.dataset.mode === mode);
  $("rules-note").textContent = NOTES[mode];
  if (!info) return;
  const {rules, authors, starting} = info, items = [];
  rules.forEach((rule, i) => {
    const pre = mode === "merged" ? mergedRule(i + 1) : ruleHistory(i + 1);
    if (!pre) return;
    const item = element("li");
    item.append(ruleOrigin(i + 1, authors[i], starting), pre);
    items.push(item);
  });
  $("rule-list").replaceChildren(...items);
}

// A rule as a view shows it (see the rule widget in widgets.js): where it came from, its
// code, and a button that goes to it on the rules page
export function ruleView(number) {
  const rule = info && info.rules[number - 1];
  const view = rule === undefined || rule === null ? element("div", "menu-note", `There's no rule ${number}.`)
    : element("div", "rule-view");
  // So it can show what the rule is now when the rules change (see showRules)
  view.dataset.ruleView = number;
  if (!rule) return view;
  const pre = element("pre", "code");
  pre.innerHTML = highlightNomsu(rule);
  const buttons = element("div", "buttons"), go = element("button", "fill", "Go to definition");
  go.type = "button";
  go.addEventListener("click", () => showRule(number));
  buttons.append(go);
  view.append(ruleOrigin(number, info.authors[number - 1], info.starting), pre, buttons);
  return view;
}

// A rule as it was enacted, with its definitions that have been replaced collapsed
function ruleHistory(number) {
  const rule = info.rules[number - 1], pre = element("pre", "piece"), at = indexesOfBytes(rule);
  pre.dataset.rule = number;
  pre.dataset.start = 0;
  pre.innerHTML = highlightNomsu(rule, {links: linksIn(info.links[number - 1], at, 0, Infinity)});
  for (const [start, stop] of info.replaced[number - 1] || []) collapse(pre, rule, at.get(start), at.get(stop));
  for (const [start, stop] of info.editable[number - 1] || []) addEdit(pre, rule, at.get(start), at.get(stop));
  return pre;
}

// A rule as it is now, from its parts, each of which is from it or a later rule that
// changed it, or null if nothing in it is in force
function mergedRule(number) {
  const parts = (info.merged || [])[number - 1] || [];
  if (!parts.length) return null;
  const pre = element("pre");
  for (const [from, start, stop, sep, edit] of parts) {
    const rule = info.rules[from - 1], at = indexesOfBytes(rule), text = rule.slice(at.get(start), at.get(stop));
    const part = element("span", from === number ? "piece" : "piece moved");
    part.dataset.rule = from;
    part.dataset.start = start;
    part.dataset.stop = stop;
    if (from !== number) part.title = `Changed by Rule ${from}`;
    part.style.setProperty("--blank", Math.max(0, sep.split("\n").length - 2));
    part.innerHTML = highlightNomsu(text, {links: linksIn(info.links[from - 1], at, start, stop)});
    if (edit) addEdit(part, text, 0, text.length);
    pre.append(part);
  }
  return pre;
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
// show that. In the rules as they are now, it can be in another rule's place, and if
// nothing in it is in force, the rules show as they were enacted.
let flashed = null;
export function showRule(number, defined) {
  let parts = partsOf(number);
  if (!parts.length && mode === "merged" && info && info.rules[number - 1] !== undefined) {
    mode = "history";
    renderRules();
    parts = partsOf(number);
  }
  const part = parts.find((p) => defined && defined[0] >= Number(p.dataset.start)
                                 && defined[0] < Number(p.dataset.stop ?? Infinity)) || parts[0];
  if (!part) return;
  showPage("rules");
  const offset = Number(part.dataset.start);
  const range = defined && rangeOfBytes(part, defined[0] - offset, defined[1] - offset);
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
    part.scrollIntoView({block: "nearest", behavior});
    flash(part);
  }
}

// Words of actions in the rules go to where they're defined
export function initRules() {
  for (const b of document.querySelectorAll("#rules-mode button")) {
    b.addEventListener("click", () => {
      mode = b.dataset.mode;
      save("nomic-rules-mode", mode);
      renderRules();
    });
  }
  renderRules();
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
    const part = def.closest(".piece"), offset = Number(part.dataset.start);
    const [start, stop] = def.dataset.action.split(",").map(Number);
    const range = rangeOfBytes(part, start - offset, stop - offset);
    if (range) CSS.highlights.set("action", new Highlight(range));
  });
  $("rule-list").addEventListener("mouseout", (e) => {
    if (e.target.closest(".def") && window.CSS && CSS.highlights) CSS.highlights.delete("action");
  });
}
