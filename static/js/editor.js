import {highlightNomsu} from "./lib/nomsu.js";
import {on} from "./connection.js";
import {referencesIn, referenceAt, personReference} from "./lib/references.js";
import {displayText, referencesAsHTML, referencesFromHTML} from "./refs.js";
import {fullNameOf} from "./people.js";
import {complete, completeMention, updateHint, isCycling, endCycle} from "./completion.js";
import {replaceEmoji} from "./emoji.js";

// An editor of Nomsu code, like the chat's editor and the proposal editor. The editor is
// a textarea with invisible text over a highlighted copy of the text. References show as
// they do elsewhere, like a person as "@Alice Aardvark" (see refRanges). Nomsu indents
// blocks by four spaces, and the editor keeps the indentation as people type. Tab
// completes actions, people and emoji (see completion.js). Each change goes through the
// browser's editing commands, so undo works.

// A touchscreen has no Shift+Enter. On a touchscreen, Enter always starts a new line, and
// a button sends.
const touch = window.matchMedia("(pointer: coarse) and (not (any-pointer: fine))").matches;

// Every editor on the page, and the editor that had focus last. Only that editor shows
// the actions that fit.
const editors = [];
let current = null;

// Some text with references in it (see lib/references.js), as the text shows in the
// editor. The format is {text, ranges}. Each reference other than a message or a time
// shows as it does elsewhere (see displayText), like a person as "@" and their name. Each
// of those references is one of the ranges.
export function forEditor(text) {
  let out = "", at = 0;
  const ranges = [];
  for (const ref of referencesIn(text)) {
    if (ref.kind === "Message" || ref.kind === "Timestamp") continue;
    const shown = displayText(ref);
    out += text.slice(at, ref.index);
    ranges.push({start: out.length, end: out.length + shown.length, text: ref.text});
    out += shown;
    at = ref.index + ref.length;
  }
  return {text: out + text.slice(at), ranges};
}

// A line's code, with each text left empty and without its comment. A text is in quotes
// or backticks, or goes from "|" to the end of the line. A comment starts with "#".
const codeOf = (line) => line.replace(/"[^"]*"|`[^`]*`|\|.*/g, '""').replace(/#.*/, "");

// Whether a line opens a block, parens, or a table. The lines after such a line are
// indented further.
const opensBlock = (line) => /[:({]$/.test(codeOf(line).trimEnd());

// Whether a line leaves parens, brackets, or braces open, not counting brackets in text
// or comments
function leavesOpen(line) {
  let depth = 0;
  for (const c of codeOf(line)) depth += "({[".includes(c) ? 1 : ")}]".includes(c) ? -1 : 0;
  return depth > 0;
}

// Show the people's names again in every editor, like after someone changes their name
function renderEditors() {
  for (const editor of editors) editor.render();
}

// Show the actions that fit the text in the editor that had focus last, like after the
// actions change
function updateHints() {
  if (current) updateHint(current);
}

export function initEditors() {
  on("users", renderEditors);
  on("actions", updateHints);
}

export class NomsuEditor {
  // The options are {area, highlight, hints, rulesOnly, submitOnEnter, onSubmit,
  // onKeydown, onChange}. `area` is the textarea, `highlight` is the element with the
  // highlighted copy, and `hints` is the element that shows the actions that fit.
  // `rulesOnly` is whether the code is always a rule, like a proposal's code, so the
  // rules' actions fit everywhere. `submitOnEnter` is whether Enter sends finished text.
  // `onSubmit()` sends the text, like after Ctrl+Enter. `onKeydown(e)` handles a key
  // before the editor does, and returns whether it handled the key. `onChange()` runs
  // after each change to the text.
  constructor({area, highlight, hints, rulesOnly = false, submitOnEnter = false, onSubmit = null, onKeydown = null,
    onChange = null}) {
    Object.assign(this, {area, highlight, hints, rulesOnly, submitOnEnter, onSubmit, onKeydown, onChange});
    // References in the editor that show as something else, like a person as "@Alice
    // Aardvark" or (Proposal 15) as "Proposal 15". The format is a list of {start, end,
    // text} in order. `start` and `end` are the reference's place in the editor's text,
    // and `text` is the reference (see lib/references.js). The ranges move with edits
    // around them. Editing inside a range turns the range into the plain text that it
    // showed. The editor's text has the references in place of their shown text (see
    // text()). Messages and times stay as raw references, since their shown forms don't
    // fit in a line.
    this.refRanges = [];
    // The text when followEdit last moved refRanges to fit the text
    this.lastValue = "";
    // Tab's place in the actions or people that fit (see completion.js)
    this.cycle = this.mentionCycle = null;
    editors.push(this);
    this.listen();
  }

  // Move refRanges to fit an edit. followEdit finds the edit by comparing the previous
  // text with the current text. followEdit expects the cursor to be at the end of the
  // typed or pasted text, or at the place of the deleted text.
  followEdit() {
    const value = this.area.value, last = this.lastValue;
    if (value === last) return;
    const shift = value.length - last.length;
    let newEnd = this.area.selectionEnd, oldEnd = newEnd - shift;
    if (oldEnd < 0 || value.slice(newEnd) !== last.slice(oldEnd)) {
      // The edit isn't at the cursor, like an edit by undo. Find the edit from the text
      // that the old and new values share at each end.
      oldEnd = last.length;
      newEnd = value.length;
      while (oldEnd > 0 && newEnd > 0 && value[newEnd - 1] === last[oldEnd - 1]) { oldEnd--; newEnd--; }
    }
    let start = 0;
    while (start < Math.min(oldEnd, newEnd) && value[start] === last[start]) start++;
    this.refRanges = this.refRanges.filter((r) => r.end <= start || r.start >= oldEnd)
      .map((r) => r.start >= oldEnd ? {...r, start: r.start + shift, end: r.end + shift} : r);
    this.lastValue = value;
  }

  // Add some references to refRanges. Each reference's format is {start, end, text}, and
  // `start` and `end` are relative to `offset`. The added references replace the old
  // references that they overlap. An example is an old reference whose text an edit put
  // back unchanged, since followEdit leaves it in place. If `all` is true, the added
  // references replace all of refRanges.
  addRanges(ranges, offset = 0, all = false) {
    this.followEdit();
    const added = ranges.map((r) => ({...r, start: r.start + offset, end: r.end + offset}));
    const kept = all ? [] : this.refRanges.filter((r) => !added.some((a) => a.start < r.end && r.start < a.end));
    this.refRanges = [...kept, ...added].sort((a, b) => a.start - b.start);
    this.render();
  }

  // Put some text with references in it in the editor, in place of the editor's text.
  // Undo doesn't bring the old text back.
  setText(text) {
    const shown = forEditor(text);
    this.area.value = this.lastValue = shown.text;
    this.refRanges = shown.ranges;
    this.render();
  }

  // Type some text with references in it, in place of the selection. Undo brings the old
  // text back.
  typeWithReferences(text) {
    const shown = forEditor(text), at = this.area.selectionStart;
    this.typeText(shown.text);
    this.addRanges(shown.ranges, at);
  }

  // The editor's text, with each reference in place of its shown text
  text() {
    this.followEdit();
    let text = "", at = 0;
    for (const r of this.refRanges) {
      text += this.area.value.slice(at, r.start) + r.text;
      at = r.end;
    }
    return text + this.area.value.slice(at);
  }

  // A person as a reference range for addRanges
  personRange(id, start) {
    return {start, end: start + 1 + fullNameOf(id).length, text: personReference(id)};
  }

  // Put a person in place of the text from `start` to the cursor. The person shows as "@"
  // and their name. Returns the index after the person.
  putPerson(id, start) {
    this.area.setSelectionRange(start, this.area.selectionStart);
    this.typeText("@" + fullNameOf(id));
    const range = this.personRange(id, start);
    this.addRanges([range]);
    return range.end;
  }

  // The editor edits references whole, like one character, and the cursor can't go inside
  // a reference. rangeAround returns the reference that contains a place in the text, or
  // undefined. A place at either end of a reference isn't inside it.
  rangeAround(pos) {
    return this.refRanges.find((r) => r.start < pos && pos < r.end);
  }

  // Keep the selection out of the middle of references, like after a click. A cursor
  // inside a reference moves to its nearer end. A selection that ends inside a reference
  // grows to cover it.
  keepSelectionWhole() {
    const {area} = this;
    if (area.value !== this.lastValue) return;
    const {selectionStart: start, selectionEnd: end, selectionDirection: direction} = area;
    const first = this.rangeAround(start), last = this.rangeAround(end);
    if (start === end && first) {
      const to = start - first.start < first.end - start ? first.start : first.end;
      area.setSelectionRange(to, to);
    } else if (first || last) {
      area.setSelectionRange(first ? first.start : start, last ? last.end : end, direction);
    }
  }

  // Step over references with the arrow keys, with or without Shift, and delete them
  // whole with Backspace and Delete. `e` is a key event from the editor. Returns whether
  // stepOverReference handled the key.
  stepOverReference(e) {
    const {area} = this;
    if (e.altKey || e.ctrlKey || e.metaKey || e.isComposing || area.value !== this.lastValue) return false;
    const {selectionStart: start, selectionEnd: end, selectionDirection: direction} = area;
    if (e.key === "Backspace" || e.key === "Delete") {
      const back = e.key === "Backspace", range = start === end
        && this.refRanges.find((r) => (back ? r.end : r.start) === start);
      // The key then deletes the selection
      if (range) area.setSelectionRange(range.start, range.end);
      return !!range;
    }
    if (e.key !== "ArrowLeft" && e.key !== "ArrowRight") return false;
    // Without Shift, an arrow key only collapses a selection
    if (!e.shiftKey && start !== end) return false;
    // The end of the selection that moves, and the end that stays, with Shift
    const left = e.key === "ArrowLeft", backward = direction === "backward";
    const moving = e.shiftKey && !backward ? end : start;
    const staying = !e.shiftKey ? null : backward ? end : start;
    const range = this.refRanges.find((r) => (left ? r.end : r.start) === moving);
    if (!range) return false;
    e.preventDefault();
    const to = left ? range.start : range.end;
    if (staying === null) area.setSelectionRange(to, to);
    else area.setSelectionRange(Math.min(to, staying), Math.max(to, staying), to < staying ? "backward" : "forward");
    return true;
  }

  // Show a reference that was just typed, like (Proposal 15), as it shows elsewhere (see
  // forEditor). The reference's ")" has to be just before the cursor.
  showTypedReference() {
    const {start, lineStart, before} = this.cursorLine();
    if (start !== this.area.selectionEnd || !before.endsWith(")")) return;
    // (lastIndexOf treats a negative start as 0, so the loop stops after the "(" at 0)
    for (let open = before.lastIndexOf("("); open >= 0; open = open > 0 ? before.lastIndexOf("(", open - 1) : -1) {
      const ref = referenceAt(this.area.value, lineStart + open);
      if (!ref || lineStart + open + ref.length !== start) continue;
      const shown = forEditor(ref.text);
      if (!shown.ranges.length) return;
      this.area.setSelectionRange(lineStart + open, start);
      this.typeText(shown.text);
      return this.addRanges(shown.ranges, lineStart + open);
    }
  }

  // Show the text in the highlighted copy. In the copy, a trailing newline needs a
  // character after it to take up space like it does in the textarea.
  render() {
    this.followEdit();
    const {value} = this.area;
    this.highlight.innerHTML = highlightNomsu(value, {ranges: this.refRanges}) + (value.endsWith("\n") ? " " : "");
    this.syncScroll();
    if (this.onChange) this.onChange();
  }

  syncScroll() {
    this.highlight.scrollTop = this.area.scrollTop;
    this.highlight.scrollLeft = this.area.scrollLeft;
  }

  // The line with the cursor. The format is {start, lineStart, lineEnd, line, before,
  // indent}. `start` is the cursor's index, `before` is the line's text before the
  // cursor, and `indent` is the line's indentation.
  cursorLine() {
    const {selectionStart: start, value} = this.area;
    const lineStart = value.lastIndexOf("\n", start - 1) + 1;
    let lineEnd = value.indexOf("\n", start);
    if (lineEnd < 0) lineEnd = value.length;
    const line = value.slice(lineStart, lineEnd);
    return {start, lineStart, lineEnd, line, before: value.slice(lineStart, start), indent: line.match(/^ */)[0]};
  }

  // Replace the selection with `text` as if it were typed
  typeText(text) {
    if (!document.execCommand("insertText", false, text)) {
      this.area.setRangeText(text, this.area.selectionStart, this.area.selectionEnd, "end");
      this.render();
    }
  }

  // Delete the text from start to end as if it were deleted by hand
  deleteText(start, end) {
    this.area.setSelectionRange(start, end);
    if (!document.execCommand("delete")) {
      this.area.setRangeText("", start, end, "end");
      this.render();
    }
  }

  // Indent (dir > 0) or dedent (dir < 0) each line that the selection touches by one
  // level. Keep the same text selected.
  shiftLines(dir) {
    const {area} = this, {selectionStart: start, selectionEnd: end, value} = area;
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
    area.setSelectionRange(from, to);
    this.typeText(shifted);
    if (lines.length === 1) {
      // Within a single line, keep the cursor or selection at the same place in the
      // line's text
      const moved = shifted.length - (to - from);
      area.setSelectionRange(Math.max(from, start + moved), Math.max(from, end + moved));
    } else {
      area.setSelectionRange(from, from + shifted.length);
    }
    updateHint(this);
  }

  // Some pasted lines, indented to the indentation of the line that they're pasted into.
  // The lines keep their indentation relative to each other.
  reindented(text) {
    const base = this.cursorLine().indent;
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
    return [lines[0].slice(Math.min(common, indentOf(lines[0]))),
      ...lines.slice(1).map(line => line.trim() ? base + line.slice(common) : "")].join("\n");
  }

  // Copying from the editor puts its references (see refRanges) on the clipboard in two
  // forms. The plain text has the references as they show, and the HTML marks each
  // reference with its text (see referencesAsHTML).
  copy(e, cut) {
    const {area} = this, start = area.selectionStart, end = area.selectionEnd;
    const inside = this.refRanges.filter((r) => r.start >= start && r.end <= end);
    if (start === end || !inside.length) return;
    e.preventDefault();
    let text = "", at = start;
    const refs = inside.map((r) => {
      text += area.value.slice(at, r.start);
      at = r.end;
      const ref = {index: text.length, length: r.text.length, text: r.text, display: area.value.slice(r.start, r.end)};
      text += r.text;
      return ref;
    });
    text += area.value.slice(at, end);
    e.clipboardData.setData("text/plain", area.value.slice(start, end));
    e.clipboardData.setData("text/html", referencesAsHTML(text, refs));
    if (cut) this.deleteText(start, end);
  }

  // Pasted references show as they do in the editor (see forEditor). The references can
  // be marked in HTML from the page, or written out, like (Person "guest:alice").
  // Multi-line pastes are re-indented to the indentation of the line being pasted into.
  paste(e) {
    const html = e.clipboardData.getData("text/html");
    const text = (html && referencesFromHTML(html)) || e.clipboardData.getData("text/plain").replace(/\r\n?/g, "\n");
    const shown = forEditor(text);
    if (shown.ranges.length) {
      e.preventDefault();
      const at = this.area.selectionStart;
      this.typeText(shown.text);
      return this.addRanges(shown.ranges, at);
    }
    if (!text.includes("\n")) return;
    e.preventDefault();
    this.typeText(this.reindented(text));
  }

  // Enter starts a new line with the line's indentation. After a line that opens a block
  // or leaves parens open, the new line is indented further. With `submitOnEnter`, Enter
  // sends the text instead, unless the text is clearly unfinished: Enter starts a new
  // line after a line that opens a block or leaves parens open, after an indented line,
  // and inside an unclosed ``` block of table talk. On a blank indented line, Enter
  // removes its indentation, so pressing Enter on a blank line sends the text.
  // Shift+Enter always starts a new line, and so does Enter on a touchscreen.
  enter(e) {
    const {lineStart, lineEnd, line, before, indent} = this.cursorLine();
    const opens = opensBlock(before) || leavesOpen(before);
    const newLine = () => this.typeText("\n" + indent + (opens ? "    " : ""));
    if (!this.submitOnEnter) return newLine();
    const start = this.area.selectionStart;
    const inFence = this.area.value.slice(0, start).split("\n").filter((l) => /^\s*```/.test(l)).length % 2 === 1;
    if (e.shiftKey || touch || opens || inFence || (indent && line.trim())) {
      newLine();
    } else if (indent) {
      this.deleteText(lineStart, lineEnd);
      updateHint(this);
    } else if (this.onSubmit) {
      this.onSubmit();
    }
  }

  keydown(e) {
    const {area} = this, mod = e.ctrlKey || e.metaKey, plain = !mod && !e.altKey && !e.isComposing;
    let completed;
    if (e.key !== "Tab" && e.key !== "Shift") endCycle(this);
    if (this.onKeydown && this.onKeydown(e)) return;
    if (mod && e.key === "Enter") {
      e.preventDefault();
      if (this.onSubmit) this.onSubmit();
    } else if ((e.key === "Enter" || e.key === " ") && plain && (completed = completeMention(this, true))) {
      // Enter or Space completes a person being typed after "@" with the first person who
      // fits. Enter does nothing else, unless the person's whole name was typed. Then
      // Enter sends the text, as Enter would without the completion.
      if (e.key === "Enter") {
        e.preventDefault();
        if (completed.whole && !e.shiftKey && !touch && this.submitOnEnter && this.onSubmit) this.onSubmit();
      }
    } else if (e.key === "Enter" && plain) {
      e.preventDefault();
      this.enter(e);
    } else if (e.key === "." && plain && !e.shiftKey && area.selectionStart === area.selectionEnd
               && /^ {4,}\.$/.test(this.cursorLine().before)) {
      // A line that starts with "..", like "..else:", goes back to the indentation of the
      // line that it continues
      e.preventDefault();
      const {start, lineStart, before} = this.cursorLine();
      area.setSelectionRange(lineStart, start);
      this.typeText(before.slice(4) + ".");
    } else if (this.stepOverReference(e)) {
      // stepOverReference stepped over a reference, or selected a reference for Backspace
      // or Delete to delete
    } else if (e.key === "Backspace" && plain && area.selectionStart === area.selectionEnd
               && /^ +$/.test(this.cursorLine().before)) {
      // With only indentation before the cursor, delete back to the previous level of
      // indentation
      e.preventDefault();
      const {start, before} = this.cursorLine();
      this.deleteText(start - (before.length % 4 || 4), start);
    } else if (e.key === "Tab" && !mod && !e.altKey) {
      // Tab completes what's being typed, or indents. Tab doesn't leave the editor.
      e.preventDefault();
      if (e.shiftKey && isCycling(this)) complete(this, -1);
      else if (e.shiftKey) this.shiftLines(-1);
      else if (area.selectionStart !== area.selectionEnd) this.shiftLines(1);
      else if (!complete(this)) this.typeText("    ");
    }
  }

  listen() {
    const {area} = this;
    area.addEventListener("input", (e) => {
      if (e.data === ":") replaceEmoji(this);
      if (e.data === ")") this.showTypedReference();
      this.render();
      updateHint(this);
    });
    area.addEventListener("focus", () => {
      // Only the editor with focus shows the actions that fit
      if (current && current !== this) {
        endCycle(current);
        current.hints.classList.add("hidden");
      }
      current = this;
      updateHint(this);
    });
    area.addEventListener("click", () => { endCycle(this); updateHint(this); });
    area.addEventListener("keyup", (e) => { if (e.key !== "Tab" && e.key !== "Shift") updateHint(this); });
    area.addEventListener("scroll", () => this.syncScroll());
    area.addEventListener("keydown", (e) => this.keydown(e));
    area.addEventListener("copy", (e) => this.copy(e, false));
    area.addEventListener("cut", (e) => this.copy(e, true));
    area.addEventListener("paste", (e) => this.paste(e));
    // The cursor can't go inside a reference (see keepSelectionWhole), except while the
    // mouse drags a selection. keepSelectionWhole fits the selection when the mouse
    // button goes up.
    let dragging = false;
    area.addEventListener("pointerdown", () => { dragging = true; });
    document.addEventListener("pointerup", () => {
      if (!dragging) return;
      dragging = false;
      this.keepSelectionWhole();
    });
    document.addEventListener("selectionchange", () => {
      if (!dragging && document.activeElement === area) this.keepSelectionWhole();
    });
  }
}
