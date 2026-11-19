import {$, keepPinned} from "./dom.js";
import {highlightNomsu} from "./nomsu.js";
import {showPrivateHint} from "./private.js";

// The editor: a textarea whose text is invisible, over a highlighted copy of it
export const code = $("code");
const log = $("log");

// Where each person, like @"alice", in the editor is, as [start, end], so that it's edited as one piece
export let mentionSpans = [];

// A trailing newline needs something after it to take up space like it does in the textarea
export function renderCode() {
  mentionSpans = [];
  $("code-hl").innerHTML = highlightNomsu(code.value, mentionSpans) + (code.value.endsWith("\n") ? " " : "");
  fitCode();
  syncScroll();
  showPrivateHint(code.value);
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
