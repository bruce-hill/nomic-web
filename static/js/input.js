import {$} from "./dom.js";
import {send} from "./connection.js";
import {code, typeText, deleteText, renderCode, fitCode, syncScroll, mentionSpans} from "./editor.js";
import {complete, updateHint, isCycling, endCycle} from "./completion.js";
import {replaceEmoji} from "./emoji.js";
import {withNames} from "./people.js";

const log = $("log");
let history = [], historyPos = 0, draft = "";
// On a touchscreen there's no Shift+Enter, so Enter always starts a new line, and the Send button sends
const touch = window.matchMedia("(pointer: coarse) and (not (any-pointer: fine))").matches;

export function editAgain(text) {
  code.focus();
  code.select();
  typeText(text);
  updateHint();
}

// Put some code from a rule in the editor as a proposal, to be changed. If a proposal is
// being written, it's added to that, since a message can only propose one thing, and if
// it's already there, it's selected. Otherwise it replaces what's there (which undo
// brings back).
export function proposeEdit(text) {
  const indented = text.split("\n").map(line => line ? "    " + line : "").join("\n");
  const {value} = code;
  code.focus();
  if (/^propose:[ \t]*(\n|$)/.test(value)) {
    // It's already there if it's on lines of its own
    const found = `${value}\n`.indexOf(`\n${indented}\n`) + 1;
    if (found > 0) {
      code.setSelectionRange(found, found + indented.length);
    } else {
      const end = value.trimEnd().length;
      code.setSelectionRange(end, value.length);
      typeText((end > "propose:".length ? "\n\n" : "\n") + indented);
    }
  } else {
    code.select();
    typeText("propose:\n" + indented);
  }
  // The cursor goes at the start of what was added, to change it
  const at = code.value.length - indented.length + 4;
  if (code.selectionStart === code.selectionEnd) code.setSelectionRange(at, at);
  updateHint();
}

// Sends code (or table talk) to run, from the editor or a panel's button, and returns whether it was sent.
// Only you see code that you run, and what it printed.
export function run(text) {
  if (!text.trim() || !send(text)) return false;
  log.scrollTop = log.scrollHeight;
  if (history[history.length - 1] !== text) history.push(text);
  historyPos = history.length;
  return true;
}

function submit() {
  if (!run(code.value.trimEnd())) return;
  code.value = "";
  renderCode();
  updateHint();
}

// A line's code, with each text (in quotes or backticks, or after "|" to the end of the line)
// left empty, and without its comment (after "#")
const codeOf = (line) => line.replace(/"[^"]*"|`[^`]*`|\|.*/g, '""').replace(/#.*/, "");

// Whether a line opens a block, parens, or a table, so the lines after it are indented further
const opensBlock = (line) => /[:({]$/.test(codeOf(line).trimEnd());

// Whether a line leaves parens, brackets, or braces open, not counting ones in text or comments
function leavesOpen(line) {
  let depth = 0;
  for (const c of codeOf(line)) depth += "({[".includes(c) ? 1 : ")}]".includes(c) ? -1 : 0;
  return depth > 0;
}

// Indent (dir > 0) or dedent (dir < 0) every line touched by the selection by one level, keeping them selected
function shiftLines(dir) {
  const {selectionStart: start, selectionEnd: end, value} = code;
  const from = value.lastIndexOf("\n", start - 1) + 1;
  // A selection ending at the very start of a line doesn't include that line
  let to = value.indexOf("\n", end > start && value[end - 1] === "\n" ? end - 1 : end);
  if (to < 0) to = value.length;
  const lines = value.slice(from, to).split("\n");
  const shifted = lines.map(line => {
    if (!line.trim()) return line;
    if (dir > 0) return "    " + line;
    const n = line.match(/^ */)[0].length;
    return line.slice(Math.min(n, n % 4 || 4));
  }).join("\n");
  if (shifted === lines.join("\n")) return;
  code.setSelectionRange(from, to);
  typeText(shifted);
  if (lines.length === 1) {
    // Within a single line, keep the cursor or selection in the same place relative to the text of the line
    const moved = shifted.length - (to - from);
    code.setSelectionRange(Math.max(from, start + moved), Math.max(from, end + moved));
  } else {
    code.setSelectionRange(from, from + shifted.length);
  }
  updateHint();
}

// Typing in the editor
export function initInput() {
  code.addEventListener("input", (e) => { if (e.data === ":") replaceEmoji(); renderCode(); updateHint(); });
  code.addEventListener("click", () => { endCycle(); updateHint(); });
  code.addEventListener("keyup", (e) => { if (e.key !== "Tab" && e.key !== "Shift") updateHint(); });
  code.addEventListener("scroll", syncScroll);
  window.addEventListener("resize", fitCode);

  $("editor").addEventListener("submit", (e) => { e.preventDefault(); submit(); code.focus(); });

  // What's copied from the page has people as they're shown, like @"alice", instead of the
  // text that they stand for, which is in the page but not shown (see personHTML)
  document.addEventListener("copy", (e) => {
    if (e.target.closest && e.target.closest("textarea, input")) return;
    const text = String(document.getSelection()), named = withNames(text);
    if (named === text) return;
    e.preventDefault();
    e.clipboardData.setData("text/plain", named);
  });

  // Re-indent multi-line pastes to sit at the indentation of the line being pasted into
  code.addEventListener("paste", (e) => {
    const text = e.clipboardData.getData("text/plain").replace(/\r\n?/g, "\n");
    if (!text.includes("\n")) return;
    e.preventDefault();
    const lineStart = code.value.lastIndexOf("\n", code.selectionStart - 1) + 1;
    const base = code.value.slice(lineStart).match(/^ */)[0];
    const lines = text.split("\n");
    const indentOf = (line) => line.match(/^ */)[0].length;
    const rest = lines.slice(1).filter(line => line.trim());
    let common = Math.min(...rest.map(indentOf));
    if (indentOf(lines[0]) > 0) {
      common = Math.min(common, indentOf(lines[0]));
    } else if (opensBlock(lines[0])) {
      // The first line's indentation was probably left out of the copy, so guess it from the lines after it
      common = Math.max(0, common - 4);
    }
    if (!isFinite(common)) common = 0;
    typeText([lines[0].slice(Math.min(common, indentOf(lines[0]))),
      ...lines.slice(1).map(line => line.trim() ? base + line.slice(common) : "")].join("\n"));
  });

  code.addEventListener("keydown", (e) => {
    const mod = e.ctrlKey || e.metaKey;
    if (e.key !== "Tab" && e.key !== "Shift") endCycle();
    if (mod && e.key === "Enter") {
      e.preventDefault();
      submit();
    } else if (mod && (e.key === "ArrowUp" || e.key === "ArrowDown")) {
      e.preventDefault();
      if (historyPos === history.length) draft = code.value;
      historyPos = Math.max(0, Math.min(history.length, historyPos + (e.key === "ArrowUp" ? -1 : 1)));
      code.value = historyPos === history.length ? draft : history[historyPos];
      renderCode();
    } else if (e.key === "Enter" && !mod && !e.altKey && !e.isComposing) {
      // Enter sends what's typed, unless it's clearly unfinished: a line that opens a block or
      // leaves parens open gets a new, further indented line, an indented line gets another
      // one like it, and a blank indented line is dedented. So pressing Enter on a blank line
      // sends it. Shift+Enter always starts a new line, and so does Enter in a ``` block of
      // table talk that hasn't been closed yet. On a touchscreen, Enter is always a new line.
      e.preventDefault();
      const start = code.selectionStart, lineStart = code.value.lastIndexOf("\n", start - 1) + 1;
      let lineEnd = code.value.indexOf("\n", start);
      if (lineEnd < 0) lineEnd = code.value.length;
      const before = code.value.slice(lineStart, start), line = code.value.slice(lineStart, lineEnd);
      const indent = line.match(/^ */)[0], opens = opensBlock(before) || leavesOpen(before);
      const inFence = code.value.slice(0, start).split("\n").filter((l) => /^\s*```/.test(l)).length % 2 === 1;
      if (e.shiftKey || touch || opens || inFence || (indent && line.trim())) {
        typeText("\n" + indent + (opens ? "    " : ""));
      } else if (indent) {
        deleteText(lineStart, lineEnd);
        updateHint();
      } else {
        submit();
      }
    } else if (e.key === "." && !mod && !e.shiftKey && !e.altKey && !e.isComposing) {
      const start = code.selectionStart, lineStart = code.value.lastIndexOf("\n", start - 1) + 1;
      const before = code.value.slice(lineStart, start);
      if (start === code.selectionEnd && /^ {4,}\.$/.test(before)) {
        // A line starting with ".." (like "..else:") goes back to the indentation of the line it continues
        e.preventDefault();
        code.setSelectionRange(lineStart, start);
        typeText(before.slice(4) + ".");
      }
    } else if (e.key === "Backspace" && !mod && !e.altKey && code.selectionStart === code.selectionEnd) {
      // With only indentation before the cursor, delete back to the previous level of indentation
      const start = code.selectionStart, lineStart = code.value.lastIndexOf("\n", start - 1) + 1;
      const before = code.value.slice(lineStart, start);
      const mention = mentionSpans.find(([, end]) => end === start);
      if (/^ +$/.test(before)) {
        e.preventDefault();
        deleteText(start - (before.length % 4 || 4), start);
      } else if (mention) {
        // A person, like @"alice", is deleted all at once
        e.preventDefault();
        deleteText(...mention);
      }
    } else if (e.key === "Delete" && !mod && !e.altKey && code.selectionStart === code.selectionEnd) {
      const mention = mentionSpans.find(([start]) => start === code.selectionStart);
      if (mention) {
        e.preventDefault();
        deleteText(...mention);
      }
    } else if ((e.key === "ArrowLeft" || e.key === "ArrowRight") && !mod && !e.altKey && !e.shiftKey
               && code.selectionStart === code.selectionEnd) {
      // The cursor steps over a person, like @"alice", in one go
      const left = e.key === "ArrowLeft", pos = code.selectionStart;
      const mention = mentionSpans.find(([start, end]) => (left ? end : start) === pos);
      if (mention) {
        e.preventDefault();
        const to = left ? mention[0] : mention[1];
        code.setSelectionRange(to, to);
      }
    } else if (e.key === "Tab" && e.shiftKey) {
      e.preventDefault();
      if (isCycling()) complete(-1);
      else shiftLines(-1);
    } else if (e.key === "Tab") {
      e.preventDefault();
      if (code.selectionStart !== code.selectionEnd) shiftLines(1);
      else if (!complete()) typeText("    ");
    }
  });
}
