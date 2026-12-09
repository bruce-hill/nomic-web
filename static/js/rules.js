import {$, element, selectedByDrag, load, save, scrollBehavior, rangeOfBytes} from "./dom.js";
import {on} from "./events.js";
import {pageAddress, ruleNumber} from "./address.js";
import {defineWidget} from "./widgets.js";
import {highlightNomsu} from "./lib/nomsu.js";
import {indexesOfBytes} from "./lib/bytes.js";
import {showPage, page} from "./sidebar.js";
import {proposeEdit} from "./proposal.js";
import {personHTML} from "./people.js";
import {formatInline} from "./format.js";

// The rules, as the server sent them (see showRules), or null before the server sends them
let info = null;
// `usedBy` has the numbers of the rules that use each rule, by number (see usesOf)
let usedBy = new Map();

// The parts of the rules page. "changes" shows the enactments, newest first. "commands"
// shows what players can do, and "events" shows what can happen. "all" shows every rule.
// With `everyRule`, "all" also shows the rules that aren't in force.
const VIEWS = ["changes", "commands", "events", "all"];
let view = VIEWS.includes(load("nomic-rules-view")) ? load("nomic-rules-view") : "commands";
let everyRule = load("nomic-rules-every") === "yes";
let query = "";
const NOTES = {
  changes: "Each proposal that passed changed some rules. The newest changes come first.",
  commands: "These are the things that players can do. Each one comes from a rule.",
  events: "The rules record these events. Other rules say what to do after each one.",
  all: "Each rule is one statement. A rule keeps its number when a proposal changes it.",
};

// Show the rules. The format of `rules` is a list of {code, kind, enactment, previous,
// in_force}. `previous` is the preceding definition's rule number, or false. The format
// of `enactments` is a list of {proposal, time, rules}, where `rules` lists rule numbers.
// `links` has a list for each rule. The format of each entry is
// [start, stop, rule, action_start, action_stop, defined_start, defined_stop], as byte
// offsets. Each entry links an action's words to the rule that defines the action, and
// gives the action that contains the words. `events` is a list of {pattern, rule,
// listeners}, and the format of each listener is {rule, label}. `commands` is a list of
// {pattern, rule}. The server works these out in Game:rule_info.
function showRules(rules, enactments, links, events, commands) {
  const first = !info, grew = info && enactments.length > info.enactments.length;
  info = {rules, enactments, links, events, commands};
  usedBy = new Map();
  rules.forEach((_, i) => {
    for (const used of usesOf(i + 1)) {
      if (!usedBy.has(used)) usedBy.set(used, []);
      usedBy.get(used).push(i + 1);
    }
  });
  const place = page === "rules" && readingPlace();
  renderRules();
  if (place) keepPlace(place);
  // The page can open at a rule's address before the rules arrive
  const address = (() => { try { return decodeURIComponent(location.hash.slice(1)); } catch { return ""; } })();
  if (first && ruleNumber(address)) goToRule(ruleNumber(address));
  // Point out the rules that changed, without scrolling away from the reading place
  if (grew) for (const number of enactments.at(-1).rules) for (const card of cardsOf(number)) flash(card);
  // Update the rules that menus show to their current text
  for (const shown of document.querySelectorAll("[data-rule-view]")) shown.replaceWith(ruleView(Number(shown.dataset.ruleView)));
}

const ruleAt = (number) => info && info.rules[number - 1];

// A definition and its preceding definitions, newest first. Follow the chain only when
// showing a rule's history or searching its older code.
function* versionsOf(rule) {
  for (; rule; rule = ruleAt(rule.previous)) yield rule;
}

// The numbers of the other rules whose actions a rule uses, in increasing order
function usesOf(number) {
  const uses = new Set();
  for (const link of info.links[number - 1] || []) if (link[2] !== number) uses.add(link[2]);
  return [...uses].sort((a, b) => a - b);
}

// The comment at the start of some code, without the "#" of each line
function leadingComment(code) {
  const lines = [];
  for (const line of code.split("\n")) {
    const comment = line.match(/^#\s?(.*)$/);
    if (!comment) break;
    lines.push(comment[1]);
  }
  return lines.join(" ").trim();
}

// The first sentence of the comment at the start of some code, or "" if there's no comment
function description(code) {
  const comment = leadingComment(code);
  const sentence = comment.match(/^.*?[.?!](?=\s|$)/);
  return sentence ? sentence[0] : comment;
}

// A button that goes to a rule
function ruleButton(number) {
  return element("button", "rule-ref", `Rule ${number}`, {onclick: (e) => {
    e.stopPropagation();
    showRule(number);
  }});
}

// The origin of a version of a rule. The game started with the version, or a proposal
// enacted it. An enactment without a proposal was enacted some other way.
function versionOrigin(version, verb) {
  const enactment = info.enactments[version.enactment - 1] || {};
  const origin = element("span", "rule-origin");
  if (!enactment.proposal) {
    origin.append(enactment.time ? `${verb} during the game` : "Starting rule");
    return origin;
  }
  origin.append(`${verb} by `);
  origin.append(...formatInline(enactment.proposal));
  return origin;
}

// What a version of a rule did to the rule, like "Added" or "Repealed"
function versionVerb(version) {
  if (version.kind === "removal") return "Repealed";
  if (version.previous) return "Changed";
  if (version.kind === "once") return "Ran once";
  return "Added";
}

// A label that says why a rule isn't in force, or null for a rule in force
function statusBadge(rule) {
  if (rule.in_force) return null;
  const kind = rule.kind;
  const text = kind === "once" ? "Ran once" : kind === "removal" ? "Repealed" : "Replaced";
  return element("span", "rule-badge", text);
}

// The code of a version of a rule, with each action's words linked to the action's
// definition. Only the latest version has links.
function codeOf(number, code, linked) {
  const pre = element("pre", "piece", {dataset: {rule: number, start: 0}});
  const at = indexesOfBytes(code), links = new Map();
  for (const [s, e, rule, actionStart, actionStop, ...defined] of linked ? info.links[number - 1] || [] : []) {
    if (at.has(s) && at.has(e))
      links.set(at.get(s), {stop: at.get(e), rule, action: [actionStart, actionStop],
                            defined: defined.length === 2 && defined});
  }
  pre.innerHTML = highlightNomsu(code, {links, personHTML});
  return pre;
}

// Some code inside a line of text, with syntax highlighting
const inlineCode = (code, cls = "") => element("code", cls, {innerHTML: highlightNomsu(code, {personHTML})});

// A list of rules after a label, like "Used by: Rule 3, Rule 9"
function ruleList(label, numbers) {
  const buttons = numbers.flatMap((n, i) => i > 0 ? [" ", ruleButton(n)] : [ruleButton(n)]);
  return element("div", "rule-uses", [`${label}: `, ...buttons]);
}

// A rule as a card: the rule's number and origin, the rule's code, the rules that the
// rule uses and that use it, and the rule's older versions. A definition in force has an
// edit button that proposes the definition again, so that the person can change it.
function ruleCard(number) {
  const rule = ruleAt(number), card = element("article", "rule-card");
  card.dataset.rule = number;
  if (!rule.in_force) card.classList.add("not-in-force");
  const head = element("div", "rule-head");
  head.append(element("strong", "", `Rule ${number}`), " · ",
              versionOrigin(rule, versionVerb(rule)));
  const badge = statusBadge(rule);
  if (badge) head.append(badge);
  if (rule.in_force && rule.kind === "definition") {
    head.append(element("button", "rule-edit", "Propose a change", {onclick: () => proposeEdit(rule.code)}));
  }
  card.append(head, codeOf(number, rule.code, true));
  const uses = usesOf(number), users = usedBy.get(number) || [];
  if (uses.length) card.append(ruleList("Uses", uses));
  if (users.length) card.append(ruleList("Used by", users));
  if (rule.previous) {
    const versions = [...versionsOf(ruleAt(rule.previous))];
    const summary = `${versions.length} older ${versions.length > 1 ? "versions" : "version"}`;
    const older = element("details", "rule-versions", [element("summary", null, summary)]);
    for (const version of versions) {
      older.append(element("div", "rule-version",
        [versionOrigin(version, versionVerb(version)), codeOf(number, version.code, false)]));
    }
    card.append(older);
  }
  return card;
}

// Whether some text matches the search, ignoring case
const matches = (...texts) => !query || texts.some((t) => t && t.toLowerCase().includes(query));

function renderChanges() {
  const list = element("ol", "rule-changes");
  for (let e = info.enactments.length - 1; e >= 0; e--) {
    const enactment = info.enactments[e];
    if (!enactment.proposal && !enactment.time) continue;
    const changed = enactment.rules.filter((n) => matches(ruleAt(n).code));
    if (!changed.length) continue;
    const head = element("div", "change-head", [versionOrigin({enactment: e + 1}, "Enacted")]);
    if (enactment.time) head.append(element("span", "change-time", new Date(enactment.time).toLocaleString()));
    const rows = element("ul");
    for (const number of changed) {
      const version = ruleAt(number);
      rows.append(element("li", null, [`${versionVerb(version)} `, ruleButton(number), " ",
        inlineCode(version.code.split("\n").find((l) => !l.startsWith("#")) || "", "change-summary")]));
    }
    list.append(element("li", null, [head, rows]));
  }
  if (!list.children.length)
    return element("p", "rules-empty", query ? "No changes match the search." : "No proposal has changed the rules yet.");
  return list;
}

// A row of a table that opens to show a rule's card
function openingRow(cells, number) {
  const row = element("tr", "opens", cells, {tabIndex: 0, "aria-expanded": "false"});
  const toggle = () => {
    const open = row.nextElementSibling && row.nextElementSibling.classList.contains("opened");
    if (open) row.nextElementSibling.remove();
    else row.after(element("tr", "opened", [element("td", null, [ruleCard(number)], {colSpan: cells.length})]));
    row.setAttribute("aria-expanded", String(!open));
  };
  row.addEventListener("click", (e) => { if (!selectedByDrag(e) && !e.target.closest("button, a")) toggle(); });
  row.addEventListener("keydown", (e) => {
    if (e.target === row && (e.key === "Enter" || e.key === " ")) { e.preventDefault(); toggle(); }
  });
  return row;
}

// A table with a header row
function table(headings, rows) {
  const head = element("thead", null, [element("tr", null, headings.map((heading) => element("th", "", heading)))]);
  return element("table", "rule-table", [head, element("tbody", null, rows)]);
}

function renderCommands() {
  const rows = [];
  for (const {pattern, rule} of info.commands) {
    const code = ruleAt(rule).code, about = description(code);
    if (!matches(pattern, code)) continue;
    const what = element("td", about ? "" : "rules-empty", about || "The rule doesn't say.");
    const said = element("td", null, [inlineCode(pattern)]), where = element("td", null, [ruleButton(rule)]);
    rows.push(openingRow([said, what, where], rule));
  }
  if (!rows.length) return element("p", "rules-empty", "No commands match the search.");
  return table(["Command", "What it does", "Rule"], rows);
}

function renderEvents() {
  const list = element("div", "rule-events");
  for (const event of info.events) {
    const code = event.rule ? ruleAt(event.rule).code : "";
    if (!matches(event.pattern, code, ...event.listeners.map((l) => l.label))) continue;
    const head = element("div", "rule-head", [inlineCode(event.pattern)]);
    if (event.rule) head.append(" ", ruleButton(event.rule));
    const card = element("article", "event-card", [head]);
    const about = description(code);
    if (about) card.append(element("p", "event-about", about));
    if (event.listeners.length) {
      const after = element("ul", "event-after");
      for (const listener of event.listeners) {
        const link = listener.rule ? [" ", ruleButton(listener.rule)] : [];
        after.append(element("li", null, ["Then ", inlineCode(listener.label), ...link]));
      }
      card.append(element("div", "rule-uses", "After the event:"), after);
    }
    const users = (event.rule && usedBy.get(event.rule) || [])
      .filter((n) => !event.listeners.some((l) => l.rule === n));
    if (users.length) card.append(ruleList("Used by", users));
    list.append(card);
  }
  if (!list.children.length) return element("p", "rules-empty", "No events match the search.");
  return list;
}

// Search a rule's code and its history without keeping copies of the history.
function matchesHistory(rule) {
  for (const version of versionsOf(rule)) if (matches(version.code)) return true;
  return false;
}

function renderAll() {
  const box = element("input", null, {type: "checkbox", checked: everyRule, onchange: () => {
    everyRule = box.checked;
    save("nomic-rules-every", everyRule ? "yes" : "no");
    renderRules();
  }});
  const wrap = element("div", null, [element("label", "rules-every", [box, " Show the rules that aren't in force"])]);
  let shown = 0;
  info.rules.forEach((rule, i) => {
    if ((rule.in_force || everyRule) && matchesHistory(rule)) {
      wrap.append(ruleCard(i + 1));
      shown++;
    }
  });
  if (!shown) wrap.append(element("p", "rules-empty", "No rules match the search."));
  return wrap;
}

function renderRules() {
  for (const b of document.querySelectorAll("#rules-mode button")) b.setAttribute("aria-pressed", b.dataset.view === view);
  $("rules-note").textContent = NOTES[view];
  if (!info) return;
  const render = {changes: renderChanges, commands: renderCommands, events: renderEvents, all: renderAll}[view];
  $("rules-body").replaceChildren(render());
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
  const card = document.querySelector(`#rules-body .rule-card[data-rule="${place.rule}"]`);
  if (!card) return;
  const top = $("rules").getBoundingClientRect().top;
  $("rules").scrollTop += card.getBoundingClientRect().top - top - place.y;
}

// Outline a card for a moment
const flashes = new WeakMap();
function flash(card) {
  card.classList.add("flash");
  clearTimeout(flashes.get(card));
  flashes.set(card, setTimeout(() => card.classList.remove("flash"), 1500));
}

// A rule as a view shows it (see the rule widget in widgets.js). The view has the rule's
// origin and the rule's code.
function ruleView(number) {
  const rule = ruleAt(number);
  const shown = rule ? element("div", "rule-view") : element("div", "menu-note", `There's no rule ${number}.`);
  // showRules uses this to update the view when the rules change
  shown.dataset.ruleView = number;
  if (!rule) return shown;
  const pre = element("pre", "code", {innerHTML: highlightNomsu(rule.code, {personHTML})});
  const head = element("div", "rule-origin",
    [`Rule ${number} · `, versionOrigin(rule, versionVerb(rule))]);
  shown.append(head, pre);
  return shown;
}

// Go to a rule's page, which is the rule on the "all" part of the rules page. The address
// of the page is "#(Rule 3)", so the browser's history has each rule that the person
// went to. If `defined` is the [start, stop] of something in the rule, as byte offsets,
// the page highlights that thing.
let flashed = null, pendingDefined = null;
function showRule(number, defined) {
  if (!ruleAt(number)) return;
  const address = pageAddress(`(Rule ${number})`);
  pendingDefined = defined;
  if (location.hash === address) goToRule(number);
  else location.hash = address;
}

// Show a rule on the "all" part of the rules page, with the thing that `showRule` was
// given to highlight. A rule that isn't in force shows with the other rules that aren't
// in force.
function goToRule(number) {
  const rule = ruleAt(number), defined = pendingDefined;
  pendingDefined = null;
  if (!rule) return;
  view = "all";
  save("nomic-rules-view", view);
  if (!rule.in_force) everyRule = true;
  query = "";
  $("rules-search").value = "";
  renderRules();
  showPage("rules");
  const card = cardsOf(number)[0];
  if (!card) return;
  const pre = card.querySelector("pre.piece");
  const range = defined && rangeOfBytes(pre, defined[0], defined[1]);
  clearTimeout(flashed);
  const behavior = scrollBehavior();
  if (range && window.CSS && CSS.highlights) {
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
  on("rules", (msg) => showRules(msg.rules || [], msg.enactments || [], msg.links || [], msg.events || [],
    msg.commands || []));
  // The rules arrive before the clickable actions (see setClickables in actions.js), so the
  // references in them, like a rule's proposal, show again as clickable
  on("actions", () => {
    const place = page === "rules" && readingPlace();
    renderRules();
    if (place) keepPlace(place);
  });
  on("show rule", showRule);
  on("rule address", goToRule);
  defineWidget("rule", {show: (w) => Number.isInteger(w.number) ? ruleView(w.number) : null});
  for (const b of document.querySelectorAll("#rules-mode button")) {
    b.addEventListener("click", () => {
      view = b.dataset.view;
      save("nomic-rules-view", view);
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
    if (!def || !window.CSS || !CSS.highlights) return;
    const [start, stop] = def.dataset.action.split(",").map(Number);
    const range = rangeOfBytes(def.closest(".piece"), start, stop);
    if (range) CSS.highlights.set("action", new Highlight(range));
  });
  body.addEventListener("mouseout", (e) => {
    if (e.target.closest(".def") && window.CSS && CSS.highlights) CSS.highlights.delete("action");
  });
}
