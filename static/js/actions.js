import {element} from "./dom.js";
import {on} from "./connection.js";
import {setClickables} from "./lib/references.js";
import {highlightNomsu, NOMSU_WORD_CHAR} from "./lib/nomsu.js";
import {personHTML} from "./people.js";
import {showRule} from "./rules.js";

// Completing actions. The server sends the actions that players can use and the ones that
// the rules can use. Code in a proposal can use the rules' actions. Each list's format is
// [{pattern, game, rule}]. `pattern` is how the action is typed, like "greet $who
// nicely". `game` is whether the game defines the action. Nomsu defines the other
// actions. `rule` is the rule that defines the action, if a rule does. Tab completes the
// words of an action up to its next argument.
let playerActions = [], ruleActions = [], inRule = false;
export let actions = playerActions;
// The tokens of an action's pattern. A token is an argument or a word.
const PATTERN_TOKEN = new RegExp(String.raw`\$\([^)]*\)|\$(?:\.\.\.|${NOMSU_WORD_CHAR}*)|[^\s$]+`, "g");

function setActions(forPlayers, forRules) {
  const prepare = (list) => {
    // An action's words, with null for each argument
    const prepared = list.map((a) => ({...a, words: a.pattern.match(PATTERN_TOKEN).map((t) => t[0] === "$" ? null : t)}));
    // The game's actions come first, since they're what the game is about
    return prepared.sort((a, b) => b.game - a.game);
  };
  playerActions = prepare(forPlayers);
  ruleActions = prepare(forRules);
  actions = inRule ? ruleActions : playerActions;
}

// The actions whose code is a proposal, like "propose:" and "check proposal:"
const PROPOSING = String.raw`(?:^|[^\w$])(?:propose|check\s+proposal)\s*`;

// Whether the cursor is in a proposal. A proposal's code is a rule. The cursor is in a
// proposal after "propose:" on its line, inside "propose (...)", or in a block under a
// line that ends with "propose:". "check proposal" works the same way. inProposal doesn't
// parse the code, so "propose:" in text or a comment can fool it.
function inProposal(area) {
  const text = area.value, start = area.selectionStart;
  const lineStart = text.lastIndexOf("\n", start - 1) + 1;
  const before = text.slice(lineStart, start);
  for (const m of before.matchAll(new RegExp(PROPOSING + "([:(])", "g"))) {
    if (m[1] === ":") return true;
    let depth = 0;
    for (const c of before.slice(m.index + m[0].length - 1)) depth += c === "(" ? 1 : c === ")" ? -1 : 0;
    if (depth > 0) return true;
  }
  // Walk up through the blocks that the cursor's line is in
  let indent = Math.min(before.length, (text.slice(lineStart).match(/^[ \t]*/) || [""])[0].length);
  for (let end = lineStart - 1; end >= 0 && indent > 0; ) {
    const begin = text.lastIndexOf("\n", end - 1) + 1, line = text.slice(begin, end);
    end = begin - 1;
    if (!line.trim()) continue;
    const lineIndent = line.match(/^[ \t]*/)[0].length;
    if (lineIndent >= indent) continue;
    if (new RegExp(PROPOSING + ":$").test(line.replace(/\s*#.*$/, "").trimEnd())) return true;
    indent = lineIndent;
  }
  return false;
}

// Use the actions that fit where the cursor is in the textarea `area`. With `rulesOnly`,
// like in the proposal editor, use the rules' actions everywhere.
export function useActionsHere(area, rulesOnly) {
  const here = rulesOnly || inProposal(area);
  if (here === inRule) return;
  inRule = here;
  actions = inRule ? ruleActions : playerActions;
}

// An action's highlighted pattern, with its word or argument number `at` underlined. If a
// rule defines the action, the element links to that rule.
export function patternElement(action, at) {
  const span = element("span");
  let html = "", last = 0, i = 0;
  for (const m of action.pattern.matchAll(PATTERN_TOKEN)) {
    const token = highlightNomsu(m[0], {personHTML});
    html += action.pattern.slice(last, m.index) + (i++ === at ? `<span class="here">${token}</span>` : token);
    last = m.index + m[0].length;
  }
  span.innerHTML = html;
  if (action.rule) {
    const link = element("button", "rule-link", `rule ${action.rule}`);
    link.type = "button";
    // Keep the cursor in the editor
    link.addEventListener("mousedown", (e) => e.preventDefault());
    link.addEventListener("click", () => showRule(action.rule));
    span.append(link);
  }
  return span;
}

export function initActions() {
  on("actions", (msg) => {
    setClickables(msg.clickables);
    setActions(msg.actions, msg.rule_actions || []);
  });
}
