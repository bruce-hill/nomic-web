import {$, element} from "./dom.js";
import {send} from "./connection.js";
import {thread} from "./threads.js";
import {code, typeText, deleteText, renderCode, fitCode, syncScroll, refRanges, forEditor, addRanges,
  setEditorText, editorText, lineBeforeCursor, showTypedReference, keepSelectionWhole,
  stepOverReference} from "./editor.js";
import {complete, completeMention, updateHint, isCycling, endCycle} from "./completion.js";
import {replaceEmoji} from "./emoji.js";
import {quoteNode} from "./format.js";
import {showPage} from "./sidebar.js";
import {messageReference, replyIn, referencesIn, withDisplayText, referencesAsHTML, referencesFromHTML}
  from "./refs.js";

const log = $("log");
let history = [], historyPos = 0, draft = "";
// On a touchscreen there's no Shift+Enter, so Enter always starts a new line, and the Send button sends
const touch = window.matchMedia("(pointer: coarse) and (not (any-pointer: fine))").matches;

// The message that what's typed replies to, by its number, or null. It shows as a quote
// above the editor, and what's sent starts with it, like "(Message 42) hi", which the page
// shows as a reply to it.
let replyingTo = null;
export function replyTo(id) {
  replyingTo = id;
  const bar = $("reply-bar");
  bar.classList.toggle("hidden", id === null);
  if (id === null) return bar.replaceChildren();
  const cancel = element("button", "reply-cancel", "×");
  cancel.type = "button";
  cancel.title = "Don't reply to this";
  cancel.setAttribute("aria-label", "Don't reply to this");
  cancel.addEventListener("click", () => { replyTo(null); code.focus(); });
  bar.replaceChildren("Replying to", quoteNode(id, messageReference(id)), cancel);
}

// Some text for the editor, which replies to a message if it starts with one (like what a
// rule's button fills in, or what was sent before), without that message
function withoutReply(text) {
  const reply = replyIn(text);
  replyTo(reply ? reply.id : null);
  return reply ? text.slice(reply.length) : text;
}

// Put some text in the editor, in place of what's there (which undo brings back), unless
// it's only a message to reply to, which keeps what's there. References in it show as they
// do elsewhere, like people as their names (see forEditor).
export function editAgain(text) {
  const reply = replyIn(text);
  if (reply && reply.length === text.length) {
    replyTo(reply.id);
    return code.focus();
  }
  const shown = forEditor(withoutReply(text));
  code.focus();
  code.select();
  typeText(shown.text);
  addRanges(shown.ranges, 0, true);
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
// Only you see code that you run, and what it printed. Table talk can reply to a message,
// by its number, which goes at the start of what's sent.
export function run(text, reply = null) {
  if (!text.trim()) return false;
  const sent = reply === null ? text : `${messageReference(reply)} ${text}`;
  if (!send(sent, thread)) return false;
  log.scrollTop = log.scrollHeight;
  if (history[history.length - 1] !== sent) history.push(sent);
  historyPos = history.length;
  return true;
}

function submit() {
  if (!run(editorText().trimEnd(), replyingTo)) return;
  // What it said is in the log
  showPage("chat");
  setEditorText("");
  replyTo(null);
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
  code.addEventListener("input", (e) => {
    if (e.data === ":") replaceEmoji();
    if (e.data === ")") showTypedReference();
    renderCode();
    updateHint();
  });
  code.addEventListener("click", () => { endCycle(); updateHint(); });
  code.addEventListener("keyup", (e) => { if (e.key !== "Tab" && e.key !== "Shift") updateHint(); });
  code.addEventListener("scroll", syncScroll);
  window.addEventListener("resize", fitCode);

  $("editor").addEventListener("submit", (e) => { e.preventDefault(); submit(); code.focus(); });

  // What's copied from the page has references (see refs.js) in two ways: as plain text,
  // they're as they're shown, like "@Alice Aardvark", and as HTML, they're marked with what
  // they are too, which pasting into the editor reads. What's selected has the references'
  // text, which is in the page but not shown (see referenceNode in format.js). Code, like
  // a proposal's, is copied as plain text as it is, since that's what runs.
  document.addEventListener("copy", (e) => {
    if (e.target.closest && e.target.closest("textarea, input")) return;
    const selection = document.getSelection(), text = String(selection);
    if (!referencesIn(text).length) return;
    const inCode = (node) => node && (node.nodeType === Node.ELEMENT_NODE ? node : node.parentElement)
      ?.closest("pre, code");
    e.preventDefault();
    const asCode = inCode(selection.anchorNode) && inCode(selection.focusNode);
    e.clipboardData.setData("text/plain", asCode ? text : withDisplayText(text));
    e.clipboardData.setData("text/html", referencesAsHTML(text));
  });

  // Copying from the editor does the same with the references in it (see refRanges)
  const copyEditor = (e, cut) => {
    const start = code.selectionStart, end = code.selectionEnd;
    const inside = refRanges.filter((r) => r.start >= start && r.end <= end);
    if (start === end || !inside.length) return;
    e.preventDefault();
    let text = "", at = start;
    const refs = inside.map((r) => {
      text += code.value.slice(at, r.start);
      at = r.end;
      const ref = {index: text.length, length: r.text.length, text: r.text, display: code.value.slice(r.start, r.end)};
      text += r.text;
      return ref;
    });
    text += code.value.slice(at, end);
    e.clipboardData.setData("text/plain", code.value.slice(start, end));
    e.clipboardData.setData("text/html", referencesAsHTML(text, refs));
    if (cut) deleteText(start, end);
  };
  code.addEventListener("copy", (e) => copyEditor(e, false));
  code.addEventListener("cut", (e) => copyEditor(e, true));

  // Pasting references (marked in HTML from the page, or written as they are, like
  // (Person "guest:alice")) shows them as they are in the editor (see forEditor), and
  // multi-line pastes are re-indented to sit at the indentation of the line being pasted into
  code.addEventListener("paste", (e) => {
    const html = e.clipboardData.getData("text/html");
    const text = (html && referencesFromHTML(html)) || e.clipboardData.getData("text/plain").replace(/\r\n?/g, "\n");
    const shown = forEditor(text);
    if (shown.ranges.length) {
      e.preventDefault();
      const at = code.selectionStart;
      typeText(shown.text);
      return addRanges(shown.ranges, at);
    }
    if (!text.includes("\n")) return;
    e.preventDefault();
    const {lineStart} = lineBeforeCursor();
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

  // The cursor can't go inside a reference (see keepSelectionWhole), except while the mouse
  // is dragging a selection, which it fits once the mouse is let go
  let dragging = false;
  code.addEventListener("pointerdown", () => { dragging = true; });
  document.addEventListener("pointerup", () => {
    if (!dragging) return;
    dragging = false;
    keepSelectionWhole();
  });
  document.addEventListener("selectionchange", () => {
    if (!dragging && document.activeElement === code) keepSelectionWhole();
  });

  code.addEventListener("keydown", (e) => {
    const mod = e.ctrlKey || e.metaKey;
    let completed;
    if (e.key !== "Tab" && e.key !== "Shift") endCycle();
    if (mod && e.key === "Enter") {
      e.preventDefault();
      submit();
    } else if (mod && (e.key === "ArrowUp" || e.key === "ArrowDown")) {
      e.preventDefault();
      if (historyPos === history.length) {
        draft = replyingTo === null ? editorText() : `${messageReference(replyingTo)} ${editorText()}`;
      }
      historyPos = Math.max(0, Math.min(history.length, historyPos + (e.key === "ArrowUp" ? -1 : 1)));
      setEditorText(withoutReply(historyPos === history.length ? draft : history[historyPos]));
    } else if ((e.key === "Enter" || e.key === " ") && !mod && !e.altKey && !e.isComposing
               && (completed = completeMention(true))) {
      // A person being typed after "@" is the first one that fits. Enter does nothing else,
      // unless all of their name was typed, which is sent then, as Enter would send it.
      if (e.key === "Enter") {
        e.preventDefault();
        if (completed.whole && !e.shiftKey && !touch) submit();
      }
    } else if (e.key === "Enter" && !mod && !e.altKey && !e.isComposing) {
      // Enter sends what's typed, unless it's clearly unfinished: a line that opens a block or
      // leaves parens open gets a new, further indented line, an indented line gets another
      // one like it, and a blank indented line is dedented. So pressing Enter on a blank line
      // sends it. Shift+Enter always starts a new line, and so does Enter in a ``` block of
      // table talk that hasn't been closed yet. On a touchscreen, Enter is always a new line.
      e.preventDefault();
      const {start, lineStart, before} = lineBeforeCursor();
      let lineEnd = code.value.indexOf("\n", start);
      if (lineEnd < 0) lineEnd = code.value.length;
      const line = code.value.slice(lineStart, lineEnd);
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
      const {start, lineStart, before} = lineBeforeCursor();
      if (start === code.selectionEnd && /^ {4,}\.$/.test(before)) {
        // A line starting with ".." (like "..else:") goes back to the indentation of the line it continues
        e.preventDefault();
        code.setSelectionRange(lineStart, start);
        typeText(before.slice(4) + ".");
      }
    } else if (stepOverReference(e)) {
      // It stepped over a reference, or selected one for Backspace or Delete to delete
    } else if (e.key === "Backspace" && !mod && !e.altKey && code.selectionStart === code.selectionEnd) {
      // With only indentation before the cursor, delete back to the previous level of indentation
      const {start, before} = lineBeforeCursor();
      if (/^ +$/.test(before)) {
        e.preventDefault();
        deleteText(start - (before.length % 4 || 4), start);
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
