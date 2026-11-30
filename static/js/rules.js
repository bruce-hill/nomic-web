import {$, element, selectedByDrag, load, save, scrollBehavior, rangeOfBytes} from "./dom.js";
import {on} from "./events.js";
import {defineWidget} from "./widgets.js";
import {highlightNomsu} from "./lib/nomsu.js";
import {indexesOfBytes} from "./lib/bytes.js";
import {showPage, page} from "./sidebar.js";
import {proposeEdit} from "./proposal.js";
import {nameNode, personHTML} from "./people.js";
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

// Show the rules. The format of `rules` is a list of {versions, in_force}, with a version
// format of {code, kind, enactment}. The format of `enactments` is a list of {author,
// proposal, time, rules}. Each item of an enactment's `rules` is [number, version], and
// `version` counts from 1. `links` has a list for each rule. The format of each entry is
// [start, stop, rule, action_start, action_stop, defined_start, defined_stop], as byte
// offsets. Each entry links an action's words to the rule that defines the action, and
// gives the action that contains the words. `events` is a list of {pattern, rule,
// listeners}, and the format of each listener is {rule, label}. `commands` is a list of
// {pattern, rule}. The server works these out in Game:rule_info.
function showRules(rules, enactments, links, events, commands) {
  const grew = info && enactments.length > info.enactments.length;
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
  // Point out the rules that changed, without scrolling away from the reading place
  if (grew) for (const [number] of enactments.at(-1).rules) for (const card of cardsOf(number)) flash(card);
  // Update the rules that menus show to their current text
  for (const shown of document.querySelectorAll("[data-rule-view]")) shown.replaceWith(ruleView(Number(shown.dataset.ruleView)));
}

const latestOf = (rule) => rule.versions[rule.versions.length - 1];
const ruleAt = (number) => info && info.rules[number - 1];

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
  const button = element("button", "rule-ref", `Rule ${number}`);
  button.type = "button";
  button.addEventListener("click", (e) => {
    e.stopPropagation();
    showRule(number);
  });
  return button;
}

// The origin of a version of a rule. The game started with the version, or a proposal
// enacted it. An enactment without a proposal was enacted some other way.
function versionOrigin(version, verb) {
  const enactment = info.enactments[version.enactment - 1] || {};
  const origin = element("span", "rule-origin");
  if (!enactment.proposal && !enactment.author) {
    origin.append(enactment.time ? `${verb} during the game` : "Starting rule");
    return origin;
  }
  origin.append(`${verb} by `);
  if (enactment.proposal) origin.append(...formatInline(enactment.proposal));
  if (enactment.author) origin.append(" from ", nameNode(enactment.author, "rule-author"));
  return origin;
}

// What a version of a rule did to the rule, like "Added" or "Repealed"
function versionVerb(version, index) {
  if (version.kind === "removal") return "Repealed";
  if (index > 0) return "Changed";
  if (version.kind === "once") return "Ran once";
  return "Added";
}

// A label that says why a rule isn't in force, or null for a rule in force
function statusBadge(rule) {
  if (rule.in_force) return null;
  const kind = latestOf(rule).kind;
  const text = kind === "once" ? "Ran once" : kind === "removal" ? "Repealed" : "Replaced";
  return element("span", "rule-badge", text);
}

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
  pre.innerHTML = highlightNomsu(code, {links, personHTML});
  return pre;
}

// Some code inside a line of text, with syntax highlighting
function inlineCode(code, cls = "") {
  const node = element("code", cls);
  node.innerHTML = highlightNomsu(code, {personHTML});
  return node;
}

// A list of rules after a label, like "Used by: Rule 3, Rule 9"
function ruleList(label, numbers) {
  const line = element("div", "rule-uses");
  line.append(`${label}: `);
  numbers.forEach((n, i) => {
    if (i > 0) line.append(" ");
    line.append(ruleButton(n));
  });
  return line;
}

// A rule as a card: the rule's number and origin, the rule's code, the rules that the
// rule uses and that use it, and the rule's older versions. A definition in force has an
// edit button that proposes the definition again, so that the person can change it.
function ruleCard(number) {
  const rule = ruleAt(number), latest = latestOf(rule), card = element("article", "rule-card");
  card.dataset.rule = number;
  if (!rule.in_force) card.classList.add("not-in-force");
  const head = element("div", "rule-head");
  head.append(element("strong", "", `Rule ${number}`), " · ",
              versionOrigin(latest, versionVerb(latest, rule.versions.length - 1)));
  const badge = statusBadge(rule);
  if (badge) head.append(badge);
  if (rule.in_force && latest.kind === "definition") {
    const edit = element("button", "rule-edit", "Propose a change");
    edit.type = "button";
    edit.addEventListener("click", () => proposeEdit(latest.code));
    head.append(edit);
  }
  card.append(head, codeOf(number, latest.code, true));
  const uses = usesOf(number), users = usedBy.get(number) || [];
  if (uses.length) card.append(ruleList("Uses", uses));
  if (users.length) card.append(ruleList("Used by", users));
  if (rule.versions.length > 1) {
    const older = element("details", "rule-versions"), summary = element("summary");
    summary.textContent = `${rule.versions.length - 1} older ${rule.versions.length > 2 ? "versions" : "version"}`;
    older.append(summary);
    for (let i = rule.versions.length - 2; i >= 0; i--) {
      const version = rule.versions[i], item = element("div", "rule-version");
      item.append(versionOrigin(version, versionVerb(version, i)), codeOf(number, version.code, false));
      older.append(item);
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
    if (!enactment.proposal && !enactment.author && !enactment.time) continue;
    const changed = enactment.rules.filter(([n, v]) => matches(ruleAt(n).versions[v - 1].code));
    if (!changed.length) continue;
    const item = element("li"), head = element("div", "change-head");
    head.append(versionOrigin({enactment: e + 1}, "Enacted"));
    if (enactment.time) head.append(element("span", "change-time", new Date(enactment.time).toLocaleString()));
    const rows = element("ul");
    for (const [number, index] of changed) {
      const version = ruleAt(number).versions[index - 1], row = element("li");
      row.append(`${versionVerb(version, index - 1)} `, ruleButton(number), " ",
                 inlineCode(version.code.split("\n").find((l) => !l.startsWith("#")) || "", "change-summary"));
      rows.append(row);
    }
    item.append(head, rows);
    list.append(item);
  }
  if (!list.children.length)
    return element("p", "rules-empty", query ? "No changes match the search." : "No proposal has changed the rules yet.");
  return list;
}

// A row of a table that opens to show a rule's card
function openingRow(cells, number) {
  const row = element("tr", "opens");
  row.tabIndex = 0;
  row.setAttribute("aria-expanded", "false");
  row.append(...cells);
  const toggle = () => {
    const open = row.nextElementSibling && row.nextElementSibling.classList.contains("opened");
    if (open) row.nextElementSibling.remove();
    else {
      const shown = element("tr", "opened"), cell = element("td");
      cell.colSpan = cells.length;
      cell.append(ruleCard(number));
      shown.append(cell);
      row.after(shown);
    }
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
  const node = element("table", "rule-table"), head = element("tr"), body = element("tbody");
  for (const heading of headings) head.append(element("th", "", heading));
  const thead = element("thead");
  thead.append(head);
  body.append(...rows);
  node.append(thead, body);
  return node;
}

function renderCommands() {
  const rows = [];
  for (const {pattern, rule} of info.commands) {
    const code = latestOf(ruleAt(rule)).code, about = description(code);
    if (!matches(pattern, code)) continue;
    const said = element("td"), what = element("td", about ? "" : "rules-empty");
    said.append(inlineCode(pattern));
    what.textContent = about || "The rule doesn't say.";
    const where = element("td");
    where.append(ruleButton(rule));
    rows.push(openingRow([said, what, where], rule));
  }
  if (!rows.length) return element("p", "rules-empty", "No commands match the search.");
  return table(["Command", "What it does", "Rule"], rows);
}

function renderEvents() {
  const list = element("div", "rule-events");
  for (const event of info.events) {
    const code = event.rule ? latestOf(ruleAt(event.rule)).code : "";
    if (!matches(event.pattern, code, ...event.listeners.map((l) => l.label))) continue;
    const card = element("article", "event-card"), head = element("div", "rule-head");
    head.append(inlineCode(event.pattern));
    if (event.rule) head.append(" ", ruleButton(event.rule));
    card.append(head);
    const about = description(code);
    if (about) card.append(element("p", "event-about", about));
    if (event.listeners.length) {
      const after = element("ul", "event-after");
      for (const listener of event.listeners) {
        const item = element("li");
        item.append("Then ", inlineCode(listener.label));
        if (listener.rule) item.append(" ", ruleButton(listener.rule));
        after.append(item);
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

function renderAll() {
  const wrap = element("div"), toggle = element("label", "rules-every"), box = element("input");
  box.type = "checkbox";
  box.checked = everyRule;
  box.addEventListener("change", () => {
    everyRule = box.checked;
    save("nomic-rules-every", everyRule ? "yes" : "no");
    renderRules();
  });
  toggle.append(box, " Show the rules that aren't in force");
  wrap.append(toggle);
  let shown = 0;
  info.rules.forEach((rule, i) => {
    if ((rule.in_force || everyRule) && matches(...rule.versions.map((v) => v.code))) {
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
// origin, the rule's code, and a button that goes to the rule on the rules page.
function ruleView(number) {
  const rule = ruleAt(number);
  const shown = rule ? element("div", "rule-view") : element("div", "menu-note", `There's no rule ${number}.`);
  // showRules uses this to update the view when the rules change
  shown.dataset.ruleView = number;
  if (!rule) return shown;
  const latest = latestOf(rule), pre = element("pre", "code");
  pre.innerHTML = highlightNomsu(latest.code, {personHTML});
  const buttons = element("div", "buttons"), go = element("button", "fill", "Go to the rule");
  go.type = "button";
  go.addEventListener("click", () => showRule(number));
  buttons.append(go);
  const head = element("div", "rule-origin");
  head.append(`Rule ${number} · `, versionOrigin(latest, versionVerb(latest, rule.versions.length - 1)));
  shown.append(head, pre, buttons);
  return shown;
}

// Show a rule on the "all" part of the rules page. If `defined` is the [start, stop] of
// something in the rule, as byte offsets, highlight that thing. A rule that isn't in force
// shows with the other rules that aren't in force.
let flashed = null;
function showRule(number, defined) {
  const rule = ruleAt(number);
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
  on("show rule", showRule);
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
