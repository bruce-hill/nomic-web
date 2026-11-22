import {$, keepPinned} from "./dom.js";
import {highlightNomsu} from "./nomsu.js";
import {showPrivateHint} from "./private.js";
import {referencesIn, referenceAt, displayText} from "./refs.js";
import {fullNameOf, personReference} from "./people.js";

// The editor is a textarea with invisible text over a highlighted copy of the text.
export const code = $("code");
const log = $("log");


// References in the editor that show as something else, like a person as "@Alice
// Aardvark" or (Proposal 15) as "Proposal 15". The format is a list of {start, end, text}
// in order. `start` and `end` are the reference's place in the editor's text, and `text`
// is the reference (see refs.js). The ranges move with edits around them. Editing inside
// a range turns the range into the plain text that it showed. The sent text has the
// references in place of their shown text (see editorText). Messages and times stay as
// raw references in the editor, since their shown forms don't fit in a line.
export let refRanges = [];
// The editor's text when followEdit last moved refRanges to fit the text
let lastValue = "";

// Move refRanges to fit an edit. followEdit finds the edit by comparing the editor's
// previous text with its current text. followEdit expects the cursor to be at the end of
// the typed or pasted text, or at the place of the deleted text.
function followEdit() {
  const value = code.value;
  if (value === lastValue) return;
  const shift = value.length - lastValue.length;
  let newEnd = code.selectionEnd, oldEnd = newEnd - shift;
  if (oldEnd < 0 || value.slice(newEnd) !== lastValue.slice(oldEnd)) {
    // The edit isn't at the cursor, like an edit by undo. Find the edit from the text that the
    // old and new values share at each end.
    oldEnd = lastValue.length;
    newEnd = value.length;
    while (oldEnd > 0 && newEnd > 0 && value[newEnd - 1] === lastValue[oldEnd - 1]) { oldEnd--; newEnd--; }
  }
  let start = 0;
  while (start < Math.min(oldEnd, newEnd) && value[start] === lastValue[start]) start++;
  refRanges = refRanges.filter((r) => r.end <= start || r.start >= oldEnd)
    .map((r) => r.start >= oldEnd ? {...r, start: r.start + shift, end: r.end + shift} : r);
  lastValue = value;
}

// Some text with references in it (see refs.js), as the text shows in the editor. The
// format is {text, ranges}. Each reference other than a message or a time shows as it
// does elsewhere (see displayText), like a person as "@" and their name. Each of those
// references is one of the ranges.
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

// Add some references to refRanges. Each reference's format is {start, end, text}, and
// `start` and `end` are relative to `offset`. The added references replace the old
// references that they overlap. An example is an old reference whose text an edit put
// back unchanged, since followEdit leaves it in place. If `all` is true, the added
// references replace all of refRanges.
export function addRanges(ranges, offset = 0, all = false) {
  followEdit();
  const added = ranges.map((r) => ({...r, start: r.start + offset, end: r.end + offset}));
  const kept = all ? [] : refRanges.filter((r) => !added.some((a) => a.start < r.end && r.start < a.end));
  refRanges = [...kept, ...added].sort((a, b) => a.start - b.start);
  renderCode();
}

// Put some text with references in it in the editor, in place of the editor's text
export function setEditorText(text) {
  const shown = forEditor(text);
  code.value = lastValue = shown.text;
  refRanges = shown.ranges;
  renderCode();
}

// The editor's text, with each reference in place of its shown text
export function editorText() {
  followEdit();
  let text = "", at = 0;
  for (const r of refRanges) {
    text += code.value.slice(at, r.start) + r.text;
    at = r.end;
  }
  return text + code.value.slice(at);
}

// The editor edits references whole, like one character, and the cursor can't go inside a
// reference. rangeAround returns the reference that contains a place in the editor's
// text, or undefined. A place at either end of a reference isn't inside it.
const rangeAround = (pos) => refRanges.find((r) => r.start < pos && pos < r.end);

// Keep the selection out of the middle of references, like after a click. A cursor inside
// a reference moves to its nearer end. A selection that ends inside a reference grows to
// cover it.
export function keepSelectionWhole() {
  if (code.value !== lastValue) return;
  const {selectionStart: start, selectionEnd: end, selectionDirection: direction} = code;
  const first = rangeAround(start), last = rangeAround(end);
  if (start === end && first) {
    const to = start - first.start < first.end - start ? first.start : first.end;
    code.setSelectionRange(to, to);
  } else if (first || last) {
    code.setSelectionRange(first ? first.start : start, last ? last.end : end, direction);
  }
}

// Step over references with the arrow keys, with or without Shift, and delete them whole
// with Backspace and Delete. `e` is a key event from the editor. Returns whether
// stepOverReference handled the key.
export function stepOverReference(e) {
  if (e.altKey || e.ctrlKey || e.metaKey || e.isComposing || code.value !== lastValue) return false;
  const {selectionStart: start, selectionEnd: end, selectionDirection: direction} = code;
  if (e.key === "Backspace" || e.key === "Delete") {
    const back = e.key === "Backspace", range = start === end
      && refRanges.find((r) => (back ? r.end : r.start) === start);
    // The key then deletes the selection
    if (range) code.setSelectionRange(range.start, range.end);
    return !!range;
  }
  if (e.key !== "ArrowLeft" && e.key !== "ArrowRight") return false;
  // Without Shift, an arrow key only collapses a selection
  if (!e.shiftKey && start !== end) return false;
  // The end of the selection that moves, and the end that stays, with Shift
  const left = e.key === "ArrowLeft", backward = direction === "backward";
  const moving = e.shiftKey && !backward ? end : start;
  const staying = !e.shiftKey ? null : backward ? end : start;
  const range = refRanges.find((r) => (left ? r.end : r.start) === moving);
  if (!range) return false;
  e.preventDefault();
  const to = left ? range.start : range.end;
  if (staying === null) code.setSelectionRange(to, to);
  else code.setSelectionRange(Math.min(to, staying), Math.max(to, staying), to < staying ? "backward" : "forward");
  return true;
}

// Show a reference that was just typed, like (Proposal 15), as it shows elsewhere (see
// forEditor). The reference's ")" has to be just before the cursor.
export function showTypedReference() {
  const {start, lineStart, before} = lineBeforeCursor();
  if (start !== code.selectionEnd || !before.endsWith(")")) return;
  for (let open = before.lastIndexOf("("); open >= 0; open = before.lastIndexOf("(", open - 1)) {
    const ref = referenceAt(code.value, lineStart + open);
    if (!ref || lineStart + open + ref.length !== start) continue;
    const shown = forEditor(ref.text);
    if (!shown.ranges.length) return;
    code.setSelectionRange(lineStart + open, start);
    typeText(shown.text);
    return addRanges(shown.ranges, lineStart + open);
  }
}

// A person as a reference range for addRanges
export const personRange = (id, start) => ({start, end: start + 1 + fullNameOf(id).length, text: personReference(id)});

// In the highlighted copy, a trailing newline needs a character after it to take up space
// like it does in the textarea
export function renderCode() {
  followEdit();
  $("code-hl").innerHTML = highlightNomsu(code.value, {ranges: refRanges})
    + (code.value.endsWith("\n") ? " " : "");
  fitCode();
  syncScroll();
  showPrivateHint(editorText());
}
// Grow the textarea to fit the typed text, up to its max-height. Keep the log scrolled to
// the bottom if it was at the bottom.
export function fitCode() {
  keepPinned(log, () => {
    code.style.height = "auto";
    code.style.height = (code.scrollHeight + code.offsetHeight - code.clientHeight) + "px";
  });
}
export function syncScroll() {
  $("code-hl").scrollTop = code.scrollTop;
  $("code-hl").scrollLeft = code.scrollLeft;
}

// The cursor's index, the index where its line starts, and the line's text before the
// cursor. The format is {start, lineStart, before}.
export function lineBeforeCursor() {
  const start = code.selectionStart, lineStart = code.value.lastIndexOf("\n", start - 1) + 1;
  return {start, lineStart, before: code.value.slice(lineStart, start)};
}

// Replace the selection with `text` as if it were typed, so that undo works
export function typeText(text) {
  if (!document.execCommand("insertText", false, text)) {
    code.setRangeText(text, code.selectionStart, code.selectionEnd, "end");
    renderCode();
  }
}

// Delete the text from start to end as if it were deleted by hand, so that undo works
export function deleteText(start, end) {
  code.setSelectionRange(start, end);
  if (!document.execCommand("delete")) {
    code.setRangeText("", start, end, "end");
    renderCode();
  }
}
