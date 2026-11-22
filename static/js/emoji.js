import {code, typeText} from "./editor.js";

// Emoji shortcodes, like :cry:, from GitHub's list (gemoji). Each entry in emojiNames is
// [name, emoji]. Typing the closing ":" of a shortcode turns it into its emoji, and Tab
// completes shortcodes.
const emojiNames = [], emojiByName = new Map();
export function loadEmoji() {
  import("https://cdn.jsdelivr.net/npm/gemoji@8.1.0/index.js").then(({gemoji}) => {
    for (const {emoji, names} of gemoji) for (const name of names) emojiNames.push([name, emoji]), emojiByName.set(name, emoji);
  }).catch(() => {});
}

// The :shortcode that's being typed before the cursor. The format is {start, fits}. `start`
// is the index of the shortcode's ":". `fits` are the emoji whose names start with the typed
// name, in the same format as the actions that fit, with the emoji as `text`. Returns null if
// no shortcode is being typed, or if no emoji fits.
export function emojiBeforeCursor() {
  const start = code.selectionStart;
  if (start !== code.selectionEnd) return null;
  const m = code.value.slice(0, start).match(/(?:^|\s):([a-z0-9_+-]+)$/);
  if (!m) return null;
  const fits = emojiNames.filter(([name]) => name.startsWith(m[1]))
    .sort((a, b) => a[0].length - b[0].length)
    .map(([name, emoji]) => ({action: {pattern: `${emoji} :${name}:`, game: true}, text: emoji}));
  return fits.length ? {start: start - m[1].length - 1, fits} : null;
}

// Turn a :shortcode: that was just finished into its emoji
export function replaceEmoji() {
  const start = code.selectionStart;
  if (start !== code.selectionEnd) return;
  const m = code.value.slice(0, start).match(/(?:^|\s):([a-z0-9_+-]+):$/);
  if (!m || !emojiByName.has(m[1])) return;
  code.setSelectionRange(start - m[1].length - 2, start);
  typeText(emojiByName.get(m[1]));
}
