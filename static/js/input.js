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
// A touchscreen has no Shift+Enter. On a touchscreen, Enter always starts a new line, and the
// Send button sends.
const touch = window.matchMedia("(pointer: coarse) and (not (any-pointer: fine))").matches;

// The number of the message that the typed text replies to, or null. The message shows as
// a quote above the editor. The sent text starts with the message's reference, like
// "(Message 42) hi", and the page shows it as a reply.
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

// Some text for the editor, without the reply at the text's start. The text can start with a
// message to reply to, like the text that a rule's button fills in or previously sent text.
// withoutReply sets the editor to reply to that message, or to no message.
function withoutReply(text) {
  const reply = replyIn(text);
  replyTo(reply ? reply.id : null);
  return reply ? text.slice(reply.length) : text;
}

// Put some text in the editor in place of the editor's text. Undo brings the old text
// back. If the text is only a message to reply to, editAgain keeps the editor's text and
// only sets the reply. References in the text show as they do elsewhere, like people as
// their names (see forEditor).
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

// Put some code from a rule in the editor as a proposal, so the person can change it. A
// message can only propose one thing. So if the editor already has a proposal,
// proposeEdit adds the code to it, or selects the code if the proposal already has it.
// Otherwise, the new proposal replaces the editor's text. Undo brings the old text back.
export function proposeEdit(text) {
  const indented = text.split("\n").map(line => line ? "    " + line : "").join("\n");
  const {value} = code;
  code.focus();
  if (/^propose:[ \t]*(\n|$)/.test(value)) {
    // The proposal already has the code if it's on lines of its own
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
  // Put the cursor at the start of the added code, so the person can change it
  const at = code.value.length - indented.length + 4;
  if (code.selectionStart === code.selectionEnd) code.setSelectionRange(at, at);
  updateHint();
}

// Send code or table talk to run, from the editor or from a panel's button. Returns
// whether the text was sent. Only you see code that you run and its output. Table talk
// can reply to a message by the message's number. The message's reference goes at the
// start of the sent text.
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
  // The log shows the result of the sent text
  showPage("chat");
  setEditorText("");
  replyTo(null);
  updateHint();
}

// A line's code, with each text left empty and without its comment. A text is in quotes
// or backticks, or goes from "|" to the end of the line. A comment starts with "#".
const codeOf = (line) => line.replace(/"[^"]*"|`[^`]*`|\|.*/g, '""').replace(/#.*/, "");

// Whether a line opens a block, parens, or a table. The lines after such a line are indented
// further.
const opensBlock = (line) => /[:({]$/.test(codeOf(line).trimEnd());

// Whether a line leaves parens, brackets, or braces open, not counting brackets in text or
// comments
function leavesOpen(line) {
  let depth = 0;
  for (const c of codeOf(line)) depth += "({[".includes(c) ? 1 : ")}]".includes(c) ? -1 : 0;
  return depth > 0;
}

// Indent (dir > 0) or dedent (dir < 0) each line that the selection touches by one level.
// Keep the same text selected.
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
    // Within a single line, keep the cursor or selection at the same place in the line's text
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

  // Text copied from the page has references (see refs.js) in two forms. The plain text
  // has the references as they're shown, like "@Alice Aardvark". The HTML also marks each
  // reference with its text, and pasting into the editor reads those marks. A selection
  // includes the references' hidden text (see referenceNode in format.js). Code, like a
  // proposal's, is copied as plain text unchanged, since that text is what runs.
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

  // Copying from the editor puts its references (see refRanges) on the clipboard in the
  // same two forms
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

  // Pasted references show as they do in the editor (see forEditor). The references can
  // be marked in HTML from the page, or written out, like (Person "guest:alice").
  // Multi-line pastes are re-indented to the indentation of the line being pasted into.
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
      // The copy probably left out the first line's indentation, so guess it from the
      // lines after
      common = Math.max(0, common - 4);
    }
    if (!isFinite(common)) common = 0;
    typeText([lines[0].slice(Math.min(common, indentOf(lines[0]))),
      ...lines.slice(1).map(line => line.trim() ? base + line.slice(common) : "")].join("\n"));
  });

  // The cursor can't go inside a reference (see keepSelectionWhole), except while the mouse
  // drags a selection. keepSelectionWhole fits the selection when the mouse button goes up.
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
      // Enter or Space completes a person being typed after "@" with the first person who
      // fits. Enter does nothing else, unless the person's whole name was typed. Then Enter
      // sends the text, as Enter would without the completion.
      if (e.key === "Enter") {
        e.preventDefault();
        if (completed.whole && !e.shiftKey && !touch) submit();
      }
    } else if (e.key === "Enter" && !mod && !e.altKey && !e.isComposing) {
      // Enter sends the typed text, unless the text is clearly unfinished. After a line
      // that opens a block or leaves parens open, Enter starts a new line that's indented
      // further. After an indented line, Enter starts another line with the same
      // indentation. On a blank indented line, Enter removes its indentation. So pressing
      // Enter on a blank line sends the text. Shift+Enter always starts a new line. Enter
      // also starts a new line inside an unclosed ``` block of table talk. On a
      // touchscreen, Enter always starts a new line.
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
        // A line that starts with "..", like "..else:", goes back to the indentation of the
        // line that it continues
        e.preventDefault();
        code.setSelectionRange(lineStart, start);
        typeText(before.slice(4) + ".");
      }
    } else if (stepOverReference(e)) {
      // stepOverReference stepped over a reference, or selected a reference for Backspace or
      // Delete to delete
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
