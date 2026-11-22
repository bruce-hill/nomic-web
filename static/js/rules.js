import {$, element, selectedByDrag, load, save} from "./dom.js";
import {highlightNomsu} from "./nomsu.js";
import {indexesOfBytes, rangeOfBytes, rangeOfIndexes} from "./bytes.js";
import {showPage, page} from "./sidebar.js";
import {proposeEdit} from "./input.js";
import {nameNode} from "./people.js";

// The origin of a rule. The game started with the rule, someone proposed it, or it was
// enacted some other way.
function ruleOrigin(number, author, starting) {
  const origin = element("div", "rule-origin", `Rule ${number} · `);
  if (number <= starting) origin.append("Starting rule");
  else if (author) origin.append("Proposed by ", nameNode(author, "rule-author"));
  else origin.append("Enacted during the game");
  return origin;
}

// The words in a rule that link to the places that define actions, for highlightNomsu. The
// words come from the rule's `links` (see showRules). linksIn only uses the part of the rule
// from byte `start` to `stop`. `at` comes from indexesOfBytes.
function linksIn(links, at, start, stop) {
  const linked = new Map(), from = at.get(start);
  for (const [s, e, number, actionStart, actionStop, ...defined] of links || []) {
    if (s >= start && e <= stop && at.has(s) && at.has(e))
      linked.set(at.get(s) - from, {stop: at.get(e) - from, rule: number, action: [actionStart, actionStop],
                                    defined: defined.length === 2 && defined});
  }
  return linked;
}

// How the rules page shows the rules. "merged" shows the rules as they are now (see
// Game:merged_rules). "history" shows each rule as it was enacted.
let mode = load("nomic-rules-mode") === "history" ? "history" : "merged", info = null;
const NOTES = {
  merged: "What's in force now, where it was first defined. A changed part is marked.",
  history: "Rules run in order, so later rules replace anything they redefine.",
};

// Show the rules. `authors` has the ID of each rule's proposer, or false. The first
// `starting` rules are the rules that the game started with. `links` has a list for each
// rule. The format of each entry in the list is [start, stop, rule, action_start,
// action_stop, defined_start, defined_stop], as byte offsets. Each entry links an
// action's words to the rule that defines the action, and gives the action that contains
// the words. `replaced` has a list of [start, stop] pairs for each rule. The pairs are
// the rule's definitions that later rules have replaced. `editable` has the same format
// for the rule's definitions that are still in force. `merged` has the parts to show for
// each rule as it is now (see Game:merged_rules).
export function showRules(rules, authors, starting, links, replaced, editable, merged) {
  const grew = info && rules.length > info.rules.length;
  info = {rules, authors, starting, links, replaced, editable, merged};
  const place = page === "rules" && readingPlace();
  renderRules();
  if (place) keepPlace(place);
  // Point out a new rule without scrolling away from the reading place
  if (grew) for (const part of partsOf(rules.length)) flash(part);
  // Update the rules that menus show to their current text
  for (const view of document.querySelectorAll("[data-rule-view]")) view.replaceWith(ruleView(Number(view.dataset.ruleView)));
}

// The parts of the rules (see mergedRule and ruleHistory) that are from a rule
const partsOf = (number) => [...document.querySelectorAll(`#rule-list .piece[data-rule="${number}"]`)];

// The reading place on the rules page, or null. The reading place is the first part of the
// rules that shows at the top. The format is {rule, start, y}. `rule` and `start` are the
// part's rule and the part's start in the rule. `y` is how far down the page the part is.
function readingPlace() {
  const top = $("rules").getBoundingClientRect().top;
  for (const part of document.querySelectorAll("#rule-list .piece")) {
    const box = part.getBoundingClientRect();
    if (box.bottom > top) return {rule: part.dataset.rule, start: part.dataset.start, y: box.top - top};
  }
  return null;
}

// Scroll the part of the rules at a reading place back to its old position, if it still
// shows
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

// A rule as a view shows it (see the rule widget in widgets.js). The view has the rule's
// origin, the rule's code, and a button that goes to the rule on the rules page.
export function ruleView(number) {
  const rule = info && info.rules[number - 1];
  const view = rule === undefined || rule === null ? element("div", "menu-note", `There's no rule ${number}.`)
    : element("div", "rule-view");
  // showRules uses this to update the view when the rules change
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

// A rule as it was enacted, with its replaced definitions collapsed
function ruleHistory(number) {
  const rule = info.rules[number - 1], pre = element("pre", "piece"), at = indexesOfBytes(rule);
  pre.dataset.rule = number;
  pre.dataset.start = 0;
  pre.innerHTML = highlightNomsu(rule, {links: linksIn(info.links[number - 1], at, 0, Infinity)});
  for (const [start, stop] of info.replaced[number - 1] || []) collapse(pre, rule, at.get(start), at.get(stop));
  for (const [start, stop] of info.editable[number - 1] || []) addEdit(pre, rule, at.get(start), at.get(stop));
  return pre;
}

// A rule as it is now, or null if nothing in it is in force. The rule is made of parts,
// and each part comes from the rule or from a later rule that changed it.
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

// Collapse the text from `from` to `to` to the text's first line. `from` and `to` are indexes
// in `text`, and `pre` shows `text`. Clicking the first line shows the rest. The text stays
// in order, so byte offsets still work. The details element is a block, so the line breaks
// after the first line and after the last line would leave blank lines. collapse keeps
// those line breaks from showing.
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

// Add a button at the start of a definition that proposes the definition again, so that
// the person can change it. The definition goes from `from` to `to`. `from` and `to` are
// indexes in `text`, and `pre` shows `text`. CSS gives the button its label, so it adds
// no text and byte offsets still work.
function addEdit(pre, text, from, to) {
  if (from === undefined || to === undefined || from >= to) return;
  // Put the button where the definition's first character starts, rather than where the text
  // before the definition ends. The text before the definition could be in a collapsed
  // definition.
  const at = rangeOfIndexes(pre, from, from + 1);
  if (!at) return;
  at.collapse(true);
  const edit = element("button", "rule-edit");
  edit.type = "button";
  edit.title = "Propose a change to this";
  edit.setAttribute("aria-label", "Edit");
  edit.addEventListener("click", (e) => {
    // The button can be inside an action's word, and clicking it shouldn't also go to the
    // action's definition
    e.stopPropagation();
    proposeEdit(text.slice(from, to));
  });
  at.insertNode(edit);
}

// Show a rule. If `defined` is the [start, stop] of something in the rule, as byte offsets,
// show that thing. In the merged rules, the thing can be in another rule's place. If nothing
// in the rule is in force, showRule switches to the rules as they were enacted.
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
  // The target might be in a collapsed definition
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

// Clicking an action's word in the rules goes to the action's definition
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
