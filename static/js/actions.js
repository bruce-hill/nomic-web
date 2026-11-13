import {$} from "./dom.js";
import {highlightNomsu, NOMSU_WORD_CHAR} from "./nomsu.js";
import {code} from "./editor.js";
import {showRule} from "./rules.js";

// Completing actions. The server sends the actions that players can use, and the ones that
// the rules can use (which code in a proposal can), as lists of {pattern, game, rule, asks},
// where pattern is how the action is typed, like "greet $who nicely", game is whether the
// game defines it (otherwise it's part of Nomsu), rule is the rule that defines it, if one
// does, and asks is whether it's a question, like "the current proposal", which the
// sidebar leaves out. Tab completes the words of an action up to its next argument.
let playerActions = [], ruleActions = [], inRule = false;
export let actions = playerActions;
const PATTERN_TOKEN = new RegExp(String.raw`\$\([^)]*\)|\$(?:\.\.\.|${NOMSU_WORD_CHAR}*)|[^\s$]+`, "g");

export function setActions(forPlayers, forRules) {
  const prepare = (list) => {
    // An action's words, with null for each argument
    const prepared = list.map((a) => ({...a, words: a.pattern.match(PATTERN_TOKEN).map((t) => t[0] === "$" ? null : t)}));
    // The game's actions come first, since they're what the game is about
    return prepared.sort((a, b) => b.game - a.game);
  };
  playerActions = prepare(forPlayers);
  ruleActions = prepare(forRules);
  actions = inRule ? ruleActions : playerActions;
  showActionList();
}

// Whether the cursor is in a proposal, whose code is a rule: after "propose:" on its line,
// inside "propose (...)", or in a block under a line that ends with "propose:". This
// doesn't parse the code, so "propose:" in text or a comment can fool it.
function inProposal() {
  const text = code.value, start = code.selectionStart;
  const lineStart = text.lastIndexOf("\n", start - 1) + 1;
  const before = text.slice(lineStart, start);
  for (const m of before.matchAll(/(?:^|[^\w$])propose\s*([:(])/g)) {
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
    if (/(?:^|[^\w$])propose\s*:$/.test(line.replace(/\s*###.*$/, "").trimEnd())) return true;
    indent = lineIndent;
  }
  return false;
}

// Use the actions that fit where the cursor is, and show them in the sidebar if that changed
export function useActionsHere() {
  const here = inProposal();
  if (here === inRule) return;
  inRule = here;
  actions = inRule ? ruleActions : playerActions;
  showActionList();
}

function showActionList() {
  $("actions-heading").textContent = inRule ? "Actions in rules" : "Actions";
  $("actions-note").textContent = inRule
    ? "What the rules can use, since this is in a proposal. Tab completes these as you type."
    : "What you can do, which changes as the rules do. Tab completes these as you type.";
  const row = (action) => {
    const div = document.createElement("div");
    div.append(patternElement(action));
    if (!action.rule && action.game) {
      const span = document.createElement("span");
      span.className = "built-in";
      span.textContent = "built in";
      div.append(span);
    }
    return div;
  };
  $("action-list").replaceChildren(...actions.filter((a) => a.game && !a.asks).map(row));
  $("language-actions").replaceChildren(...actions.filter((a) => !a.game).map(row));
}

// An action's pattern, highlighted, with its word or argument number `at` underlined, and
// a link to the rule that defines it
export function patternElement(action, at) {
  const span = document.createElement("span");
  let html = "", last = 0, i = 0;
  for (const m of action.pattern.matchAll(PATTERN_TOKEN)) {
    const token = highlightNomsu(m[0]);
    html += action.pattern.slice(last, m.index) + (i++ === at ? `<span class="here">${token}</span>` : token);
    last = m.index + m[0].length;
  }
  span.innerHTML = html;
  if (action.rule) {
    const link = document.createElement("button");
    link.type = "button";
    link.className = "rule-link";
    link.textContent = `rule ${action.rule}`;
    // Keep the cursor in the editor
    link.addEventListener("mousedown", (e) => e.preventDefault());
    link.addEventListener("click", () => showRule(action.rule));
    span.append(link);
  }
  return span;
}
