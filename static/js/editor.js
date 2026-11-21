import {$, keepPinned} from "./dom.js";
import {highlightNomsu} from "./nomsu.js";
import {showPrivateHint} from "./private.js";
import {referencesIn} from "./refs.js";
import {fullNameOf, personReference} from "./people.js";

// The editor: a textarea whose text is invisible, over a highlighted copy of it
export const code = $("code");
const log = $("log");


// References in the editor that show as something else, like a person as "@Alice
// Aardvark", as {start, end, text}: where they are in what's typed, and the reference
// (see refs.js), in order. They move with what's typed around them, and one that's edited
// inside becomes the plain text it shows as. What's sent has the references in their
// place (see editorText). Other references, like (Proposal 15), are typed as themselves.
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
// ranges}: each person shows as "@" and their name, which is one of the ranges
export function forEditor(text) {
  let out = "", at = 0;
  const ranges = [];
  for (const ref of referencesIn(text)) {
    if (ref.kind !== "Person" || typeof ref.args[0] !== "string") continue;
    const shown = "@" + fullNameOf(ref.args[0]);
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

// Replace the selection with `text` as if it were typed, so that undo works
// Where the cursor is, where its line starts, and the text of the line before it
export function lineBeforeCursor() {
  const start = code.selectionStart, lineStart = code.value.lastIndexOf("\n", start - 1) + 1;
  return {start, lineStart, before: code.value.slice(lineStart, start)};
}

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
