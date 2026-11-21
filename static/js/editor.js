import {$, keepPinned} from "./dom.js";
import {highlightNomsu} from "./nomsu.js";
import {showPrivateHint} from "./private.js";
import {referencesIn, referenceAt, displayText} from "./refs.js";
import {fullNameOf, personReference} from "./people.js";

// The editor: a textarea whose text is invisible, over a highlighted copy of it
export const code = $("code");
const log = $("log");


// References in the editor that show as something else, like a person as "@Alice
// Aardvark", or (Proposal 15) as "Proposal 15", as {start, end, text}: where they are in
// what's typed, and the reference (see refs.js), in order. They move with what's typed
// around them, and one that's edited inside becomes the plain text it shows as. What's
// sent has the references in their place (see editorText). Messages and times are typed
// as themselves, since they show as more than fits in a line.
export let refRanges = [];
// What the editor had when refRanges were last moved to fit it
let lastValue = "";

// Move refRanges to fit an edit, which is worked out from what the editor had and has now,
// and where the cursor is now, which is the end of what was typed or pasted (or where
// what was deleted was)
function followEdit() {
  const value = code.value;
  if (value === lastValue) return;
  const shift = value.length - lastValue.length;
  let newEnd = code.selectionEnd, oldEnd = newEnd - shift;
  if (oldEnd < 0 || value.slice(newEnd) !== lastValue.slice(oldEnd)) {
    // Not at the cursor, like an edit by undo, so it's from what they have in common at each end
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

// Some text with references in it (see refs.js), as it shows in the editor, as {text,
// ranges}: each one, other than a message or a time, shows as it does elsewhere (see
// displayText), like a person as "@" and their name, which is one of the ranges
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

// Add some references to refRanges, as {start, end, text}, where `start` is from `offset`,
// in place of any that they overlap (like ones where text that was the same was put back,
// which an edit leaves as they were), or in place of all of them if they're `all` there is
export function addRanges(ranges, offset = 0, all = false) {
  followEdit();
  const added = ranges.map((r) => ({...r, start: r.start + offset, end: r.end + offset}));
  const kept = all ? [] : refRanges.filter((r) => !added.some((a) => a.start < r.end && r.start < a.end));
  refRanges = [...kept, ...added].sort((a, b) => a.start - b.start);
  renderCode();
}

// Put some text with references in it in the editor, in place of what's there
export function setEditorText(text) {
  const shown = forEditor(text);
  code.value = lastValue = shown.text;
  refRanges = shown.ranges;
  renderCode();
}

// What's in the editor, with each reference in it in place of what it shows as
export function editorText() {
  followEdit();
  let text = "", at = 0;
  for (const r of refRanges) {
    text += code.value.slice(at, r.start) + r.text;
    at = r.end;
  }
  return text + code.value.slice(at);
}

// References in the editor are edited whole, like one character: the cursor can't go inside
// one. The reference around a place in what's typed, with the place inside it (not at
// either end), or undefined if there isn't one
const rangeAround = (pos) => refRanges.find((r) => r.start < pos && pos < r.end);

// Keep the selection out of the middle of references, like after a click: a cursor in one
// goes to its nearer end, and a selection that ends in one grows to cover it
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

// Step over references with the arrow keys (with Shift too), and delete them whole with
// Backspace and Delete, for a key that's pressed in the editor. Returns whether it did.
export function stepOverReference(e) {
  if (e.altKey || e.ctrlKey || e.metaKey || e.isComposing || code.value !== lastValue) return false;
  const {selectionStart: start, selectionEnd: end, selectionDirection: direction} = code;
  if (e.key === "Backspace" || e.key === "Delete") {
    const back = e.key === "Backspace", range = start === end
      && refRanges.find((r) => (back ? r.end : r.start) === start);
    // (The key deletes what's selected)
    if (range) code.setSelectionRange(range.start, range.end);
    return !!range;
  }
  if (e.key !== "ArrowLeft" && e.key !== "ArrowRight") return false;
  // (Without Shift, an arrow key only collapses a selection)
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

// A reference that was just typed, like (Proposal 15), whose ")" is just before the cursor,
// shows as it does elsewhere (see forEditor)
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

// A person as a reference, which addRanges takes
export const personRange = (id, start) => ({start, end: start + 1 + fullNameOf(id).length, text: personReference(id)});

// A trailing newline needs something after it to take up space like it does in the textarea
export function renderCode() {
  followEdit();
  $("code-hl").innerHTML = highlightNomsu(code.value, {ranges: refRanges})
    + (code.value.endsWith("\n") ? " " : "");
  fitCode();
  syncScroll();
  showPrivateHint(editorText());
}
// Grow the textarea to fit what's typed, up to its max-height, keeping the log pinned if it was at the bottom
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

// Where the cursor is, where its line starts, and the text of the line before it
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
