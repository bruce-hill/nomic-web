import {code, typeText} from "./editor.js";

// Emoji shortcodes, like :cry:, as [name, emoji], from GitHub's list (gemoji). Typing the
// closing ":" of one turns it into its emoji, and Tab completes them.
const emojiNames = [], emojiByName = new Map();
export function loadEmoji() {
  import("https://cdn.jsdelivr.net/npm/gemoji@8.1.0/index.js").then(({gemoji}) => {
    for (const {emoji, names} of gemoji) for (const name of names) emojiNames.push([name, emoji]), emojiByName.set(name, emoji);
  }).catch(() => {});
}

// The :shortcode being typed before the cursor, as {start, fits}: start is where its ":" is,
// and fits are the emoji whose names start with what's typed, like the actions that fit,
// where text is the emoji. Returns null if none is being typed, or none fits.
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
