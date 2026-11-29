import {$, element, button, selectedByDrag, load, save, scrollBehavior, canHighlight} from "./dom.js";
import {highlightNomsu} from "./nomsu.js";
import {indexesOfBytes, rangeOfBytes} from "./bytes.js";
import {showPage, page} from "./sidebar.js";
import {proposeEdit} from "./proposal.js";
import {nameNode} from "./people.js";
import {formatInline} from "./format.js";

// The rules, as the server sent them (see showRules), or null before the server sends them
let info = null;
// `usedBy` has the numbers of the rules that use each rule, by number (see usesOf)
let usedBy = new Map();

// The parts of the rules page. "changes" shows the enactments, newest first. "commands"
// shows what players can do, and "events" shows what can happen. "all" shows every rule.
// With `everyRule`, "all" also shows the rules that aren't in force.
const NOTES = {
  changes: "Each proposal that passed changed some rules. The newest changes come first.",
  commands: "These are the things that players can do. Each one comes from a rule.",
  events: "The rules record these events. Other rules say what to do after each one.",
  all: "Each rule is one statement. A rule keeps its number when a proposal changes it.",
};
let view = Object.hasOwn(NOTES, load("nomic-rules-view")) ? load("nomic-rules-view") : "commands";
let everyRule = load("nomic-rules-every") === "yes";
let query = "";

// Show the rules. The format of `rules` is a list of {versions, in_force}, with a version
// format of {code, kind, enactment}. The format of `enactments` is a list of {author,
// proposal, time, rules}. Each item of an enactment's `rules` is [number, version], and
// `version` counts from 1. `links` has a list for each rule. The format of each entry is
// [start, stop, rule, action_start, action_stop, defined_start, defined_stop], as byte
// offsets. Each entry links an action's words to the rule that defines the action, and
// gives the action that contains the words. `events` is a list of {pattern, rule,
// listeners}, and the format of each listener is {rule, label}. `commands` is a list of
// {pattern, rule}. The server works these out in Game:rule_info.
export function showRules(rules, enactments, links, events, commands) {
  const grew = info && enactments.length > info.enactments.length;
  info = {rules, enactments, links, events, commands};
  usedBy = new Map();
  rules.forEach((_, i) => {
    for (const used of usesOf(i + 1)) usedBy.set(used, [...usedBy.get(used) || [], i + 1]);
  });
  const place = page === "rules" && readingPlace();
  renderRules();
  if (place) keepPlace(place);
  // Point out the rules that changed, without scrolling away from the reading place
  if (grew) for (const [number] of enactments.at(-1).rules) for (const card of cardsOf(number)) flash(card);
  // Update the rules that menus show to their current text
  for (const shown of document.querySelectorAll("[data-rule-view]")) shown.replaceWith(ruleView(Number(shown.dataset.ruleView)));
}

const latestOf = (rule) => rule.versions.at(-1);
const ruleAt = (number) => info && info.rules[number - 1];

// The numbers of the other rules whose actions a rule uses, in increasing order
function usesOf(number) {
  const uses = new Set((info.links[number - 1] || []).map((link) => link[2]));
  uses.delete(number);
  return [...uses].sort((a, b) => a - b);
}

// The first sentence of the comment at the start of some code, without the "#" of each
// line, or "" if there's no comment
function description(code) {
  const lines = [];
  for (const line of code.split("\n")) {
    const comment = line.match(/^#\s?(.*)$/);
    if (!comment) break;
    lines.push(comment[1]);
  }
  const comment = lines.join(" ").trim(), sentence = comment.match(/^.*?[.?!](?=\s|$)/);
  return sentence ? sentence[0] : comment;
}

// A button that goes to a rule
const ruleButton = (number) => button("rule-ref", `Rule ${number}`, (e) => {
  e.stopPropagation();
  showRule(number);
});

// The origin of a version of a rule. The game started with the version, or a proposal
// enacted it. An enactment without a proposal was enacted some other way.
function versionOrigin(version, verb) {
  const enactment = info.enactments[version.enactment - 1] || {};
  if (!enactment.proposal && !enactment.author) {
    return element("span", "rule-origin", enactment.time ? `${verb} during the game` : "Starting rule");
  }
  const origin = element("span", "rule-origin", `${verb} by `);
  if (enactment.proposal) origin.append(...formatInline(enactment.proposal));
  if (enactment.author) origin.append(" from ", nameNode(enactment.author, "rule-author"));
  return origin;
}

// What a version of a rule did to the rule, like "Added" or "Repealed"
function versionVerb(version, index) {
  if (version.kind === "removal") return "Repealed";
  if (index > 0) return "Changed";
  return version.kind === "once" ? "Ran once" : "Added";
}

// The origin of a rule's latest version
const latestOrigin = (rule) => versionOrigin(latestOf(rule), versionVerb(latestOf(rule), rule.versions.length - 1));

// The code of a version of a rule, with each action's words linked to the action's
// definition. Only the latest version has links.
function codeOf(number, code, linked) {
  const pre = element("pre", "piece");
  pre.dataset.rule = number;
  pre.dataset.start = 0;
  const at = indexesOfBytes(code), links = new Map();
  for (const [s, e, rule, actionStart, actionStop, ...defined] of linked ? info.links[number - 1] || [] : []) {
    if (at.has(s) && at.has(e))
      links.set(at.get(s), {stop: at.get(e), rule, action: [actionStart, actionStop],
                            defined: defined.length === 2 && defined});
  }
  pre.innerHTML = highlightNomsu(code, {links});
  return pre;
}

// Some code with syntax highlighting, in an element with the tag `tag`
function highlighted(tag, cls, code) {
  const node = element(tag, cls);
  node.innerHTML = highlightNomsu(code);
  return node;
}

// A list of rules after a label, like "Used by: Rule 3, Rule 9"
function ruleList(label, numbers) {
  return element("div", "rule-uses", `${label}: `, ...numbers.flatMap((n, i) => [i > 0 ? " " : "", ruleButton(n)]));
}

// A rule as a card: the rule's number and origin, the rule's code, the rules that the
// rule uses and that use it, and the rule's older versions. A definition in force has an
// edit button that proposes the definition again, so that the person can change it.
function ruleCard(number) {
  const rule = ruleAt(number), latest = latestOf(rule), card = element("article", "rule-card");
  card.dataset.rule = number;
  if (!rule.in_force) card.classList.add("not-in-force");
  const head = element("div", "rule-head", element("strong", "", `Rule ${number}`), " · ", latestOrigin(rule));
  // A label says why a rule isn't in force
  if (!rule.in_force) {
    head.append(element("span", "rule-badge", {once: "Ran once", removal: "Repealed"}[latest.kind] || "Replaced"));
  }
  if (rule.in_force && latest.kind === "definition") {
    head.append(button("rule-edit", "Propose a change", () => proposeEdit(latest.code)));
  }
  card.append(head, codeOf(number, latest.code, true));
  const uses = usesOf(number), users = usedBy.get(number) || [];
  if (uses.length) card.append(ruleList("Uses", uses));
  if (users.length) card.append(ruleList("Used by", users));
  const count = rule.versions.length - 1;
  if (count > 0) {
    const summary = element("summary", null, `${count} older version${count > 1 ? "s" : ""}`);
    const older = element("details", "rule-versions", summary);
    for (let i = count - 1; i >= 0; i--) {
      const version = rule.versions[i];
      older.append(element("div", "rule-version", versionOrigin(version, versionVerb(version, i)),
                           codeOf(number, version.code, false)));
    }
    card.append(older);
  }
  return card;
}

// Whether some text matches the search, ignoring case
const matches = (...texts) => !query || texts.some((t) => t && t.toLowerCase().includes(query));

// A note that nothing matches the search
const empty = (text) => element("p", "rules-empty", text);

function renderChanges() {
  const list = element("ol", "rule-changes");
  for (let e = info.enactments.length - 1; e >= 0; e--) {
    const enactment = info.enactments[e];
    if (!enactment.proposal && !enactment.author && !enactment.time) continue;
    const changed = enactment.rules.filter(([n, v]) => matches(ruleAt(n).versions[v - 1].code));
    if (!changed.length) continue;
    const head = element("div", "change-head", versionOrigin({enactment: e + 1}, "Enacted"));
    if (enactment.time) head.append(element("span", "change-time", new Date(enactment.time).toLocaleString()));
    const rows = changed.map(([number, index]) => {
      const version = ruleAt(number).versions[index - 1];
      const summary = version.code.split("\n").find((l) => !l.startsWith("#")) || "";
      return element("li", null, `${versionVerb(version, index - 1)} `, ruleButton(number), " ",
                     highlighted("code", "change-summary", summary));
    });
    list.append(element("li", null, head, element("ul", null, ...rows)));
  }
  if (list.children.length) return list;
  return empty(query ? "No changes match the search." : "No proposal has changed the rules yet.");
}

// A row of a table that opens to show a rule's card
function openingRow(cells, number) {
  const row = element("tr", "opens", ...cells);
  row.tabIndex = 0;
  row.setAttribute("aria-expanded", "false");
  const toggle = () => {
    const open = row.nextElementSibling && row.nextElementSibling.classList.contains("opened");
    if (open) row.nextElementSibling.remove();
    else {
      const cell = element("td", null, ruleCard(number));
      cell.colSpan = cells.length;
      row.after(element("tr", "opened", cell));
    }
    row.setAttribute("aria-expanded", String(!open));
  };
  row.addEventListener("click", (e) => { if (!selectedByDrag(e) && !e.target.closest("button, a")) toggle(); });
  row.addEventListener("keydown", (e) => {
    if (e.target === row && (e.key === "Enter" || e.key === " ")) { e.preventDefault(); toggle(); }
  });
  return row;
}

function renderCommands() {
  const rows = [];
  for (const {pattern, rule} of info.commands) {
    const code = latestOf(ruleAt(rule)).code, about = description(code);
    if (!matches(pattern, code)) continue;
    rows.push(openingRow([element("td", null, highlighted("code", "", pattern)),
      element("td", about ? "" : "rules-empty", about || "The rule doesn't say."),
      element("td", null, ruleButton(rule))], rule));
  }
  if (!rows.length) return empty("No commands match the search.");
  const head = element("tr", null, ...["Command", "What it does", "Rule"].map((h) => element("th", "", h)));
  return element("table", "rule-table", element("thead", null, head), element("tbody", null, ...rows));
}

function renderEvents() {
  const list = element("div", "rule-events");
  for (const event of info.events) {
    const code = event.rule ? latestOf(ruleAt(event.rule)).code : "";
    if (!matches(event.pattern, code, ...event.listeners.map((l) => l.label))) continue;
    const head = element("div", "rule-head", highlighted("code", "", event.pattern));
    if (event.rule) head.append(" ", ruleButton(event.rule));
    const card = element("article", "event-card", head), about = description(code);
    if (about) card.append(element("p", "event-about", about));
    if (event.listeners.length) {
      const after = element("ul", "event-after", ...event.listeners.map((listener) =>
        element("li", null, "Then ", highlighted("code", "", listener.label),
                ...listener.rule ? [" ", ruleButton(listener.rule)] : [])));
      card.append(element("div", "rule-uses", "After the event:"), after);
    }
    const users = (event.rule && usedBy.get(event.rule) || [])
      .filter((n) => !event.listeners.some((l) => l.rule === n));
    if (users.length) card.append(ruleList("Used by", users));
    list.append(card);
  }
  if (!list.children.length) return empty("No events match the search.");
  return list;
}

function renderAll() {
  const box = element("input");
  box.type = "checkbox";
  box.checked = everyRule;
  box.addEventListener("change", () => {
    everyRule = box.checked;
    save("nomic-rules-every", everyRule ? "yes" : "no");
    renderRules();
  });
  const wrap = element("div", null, element("label", "rules-every", box, " Show the rules that aren't in force"));
  const cards = info.rules.map((rule, i) => (rule.in_force || everyRule) && matches(...rule.versions.map((v) => v.code))
    ? ruleCard(i + 1) : null).filter(Boolean);
  wrap.append(...cards.length ? cards : [empty("No rules match the search.")]);
  return wrap;
}

function renderRules() {
  for (const b of document.querySelectorAll("#rules-mode button")) b.setAttribute("aria-pressed", b.dataset.view === view);
  $("rules-note").textContent = NOTES[view];
  if (!info) return;
  const render = {changes: renderChanges, commands: renderCommands, events: renderEvents, all: renderAll}[view];
  $("rules-body").replaceChildren(render());
}

// Show a part of the rules page
function setView(name) {
  view = name;
  save("nomic-rules-view", view);
}

// The cards on the rules page that show a rule
const cardsOf = (number) => [...document.querySelectorAll(`#rules-body .rule-card[data-rule="${number}"]`)];

// The reading place on the rules page, or null. The reading place is the first card that
// shows at the top. The format is {rule, y}. `rule` is the card's rule, and `y` is how far
// down the page the card is.
function readingPlace() {
  const top = $("rules").getBoundingClientRect().top;
  for (const card of document.querySelectorAll("#rules-body .rule-card")) {
    const box = card.getBoundingClientRect();
    if (box.bottom > top) return {rule: card.dataset.rule, y: box.top - top};
  }
  return null;
}

// Scroll the card at a reading place back to its old position, if the card still shows
function keepPlace(place) {
  const card = cardsOf(place.rule)[0];
  if (card) $("rules").scrollTop += card.getBoundingClientRect().top - $("rules").getBoundingClientRect().top - place.y;
}

// Outline a card for a moment
const flashes = new WeakMap();
function flash(card) {
  card.classList.add("flash");
  clearTimeout(flashes.get(card));
  flashes.set(card, setTimeout(() => card.classList.remove("flash"), 1500));
}

// A rule as a view shows it (see the rule widget in widgets.js). The view has the rule's
// origin, the rule's code, and a button that goes to the rule on the rules page.
export function ruleView(number) {
  const rule = ruleAt(number);
  const shown = rule ? element("div", "rule-view") : element("div", "menu-note", `There's no rule ${number}.`);
  // showRules uses this to update the view when the rules change
  shown.dataset.ruleView = number;
  if (!rule) return shown;
  shown.append(element("div", "rule-origin", `Rule ${number} · `, latestOrigin(rule)),
               highlighted("pre", "code", latestOf(rule).code),
               element("div", "buttons", button("fill", "Go to the rule", () => showRule(number))));
  return shown;
}

// Show a rule on the "all" part of the rules page. If `defined` is the [start, stop] of
// something in the rule, as byte offsets, highlight that thing. A rule that isn't in force
// shows with the other rules that aren't in force.
let flashed = null;
export function showRule(number, defined) {
  const rule = ruleAt(number);
  if (!rule) return;
  setView("all");
  if (!rule.in_force) everyRule = true;
  query = "";
  $("rules-search").value = "";
  renderRules();
  showPage("rules");
  const card = cardsOf(number)[0];
  if (!card) return;
  const range = defined && rangeOfBytes(card.querySelector("pre.piece"), defined[0], defined[1]);
  clearTimeout(flashed);
  const behavior = scrollBehavior();
  if (range && canHighlight()) {
    const box = $("rules"), top = range.getBoundingClientRect().top - box.getBoundingClientRect().top;
    box.scrollBy({top: top - box.clientHeight / 3, behavior});
    CSS.highlights.set("defined", new Highlight(range));
    flashed = setTimeout(() => CSS.highlights.delete("defined"), 1500);
  } else {
    card.scrollIntoView({block: "start", behavior});
    flash(card);
  }
}

// Clicking an action's word in the rules goes to the action's definition
export function initRules() {
  for (const b of document.querySelectorAll("#rules-mode button")) {
    b.addEventListener("click", () => {
      setView(b.dataset.view);
      renderRules();
      $("rules").scrollTop = 0;
    });
  }
  $("rules-search").addEventListener("input", (e) => {
    query = e.target.value.trim().toLowerCase();
    renderRules();
  });
  renderRules();
  const body = $("rules-body");
  body.addEventListener("click", (e) => {
    const def = e.target.closest(".def");
    if (!def || selectedByDrag(e)) return;
    const [start, stop] = def.dataset.defined.split(",").map(Number);
    showRule(Number(def.dataset.rule), def.dataset.defined ? [start, stop] : null);
  });
  // Pointing at an action's word highlights the whole action, with its arguments
  body.addEventListener("mouseover", (e) => {
    const def = e.target.closest(".def");
    if (!def || !canHighlight()) return;
    const [start, stop] = def.dataset.action.split(",").map(Number);
    const range = rangeOfBytes(def.closest(".piece"), start, stop);
    if (range) CSS.highlights.set("action", new Highlight(range));
  });
  body.addEventListener("mouseout", (e) => {
    if (e.target.closest(".def") && canHighlight()) CSS.highlights.delete("action");
  });
}
