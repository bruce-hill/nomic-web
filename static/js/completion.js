import {$, element} from "./dom.js";
import {everyone, nameOf, fullNameOf} from "./people.js";
import {NOMSU_WORD, NOMSU_NUM} from "./nomsu.js";
import {code, typeText, deleteText, addRanges, personRange, refRanges, lineBeforeCursor} from "./editor.js";
import {actions, useActionsHere, patternElement} from "./actions.js";
import {emojiBeforeCursor} from "./emoji.js";

// The action being typed on the current line before the cursor, inside the innermost open
// parens, table, or list. The format is {tokens, partial, spaced}. `tokens` lists the
// action's words, with null for each argument. `partial` is whether the last word is still
// being typed. `spaced` is whether the line is empty or ends in whitespace. Returns null if
// the cursor is in text or a comment.
const TYPED_WORD = /[^\s"`|(){}[\];:,$.#]+/y, TYPED_TEXT = /"[^"\n]*"|`[^`\n]*`/y;
const TYPED_NAME = /@[A-Za-z0-9_-]*/y;
function actionBeforeCursor() {
  const line = lineBeforeCursor().before;
  const stack = [], match = (re, i) => { re.lastIndex = i; const m = re.exec(line); return m ? m[0].length : 0; };
  let tokens = [], i = 0, n, partial = false;
  while (i < line.length) {
    const c = line[i];
    partial = false;
    if (/\s/.test(c)) i++;
    else if (c === "#" || c === "|") return null;
    else if (c === '"' || c === "`") {
      if (!(n = match(TYPED_TEXT, i))) return null;
      tokens.push(null);
      i += n;
    }
    else if ("({[".includes(c)) {
      stack.push(tokens);
      tokens = [];
      i++;
    }
    else if (")}]".includes(c)) { tokens = stack.pop() || []; tokens.push(null); i++; }
    else if (";:,".includes(c)) { tokens = []; i++; }
    else if (c === "$") { tokens.push(null); i += 1 + match(NOMSU_WORD, i + 1); }
    // Someone being typed after "@", like @alice, is an argument (see completeMention)
    else if (c === "@" && (n = match(TYPED_NAME, i))) { tokens.push(null); i += n; partial = true; }
    // An index, like the ".points" in "$game.points", is part of the argument before it
    else if (c === ".") i += 1 + (tokens[tokens.length - 1] === null ? match(NOMSU_WORD, i + 1) : 0);
    else if (/[0-9]/.test(c) && (n = match(NOMSU_NUM, i))) { tokens.push(null); i += n; }
    else { n = match(TYPED_WORD, i); tokens.push(line.substr(i, n)); i += n; partial = true; }
  }
  return {tokens, partial, spaced: !line || /\s$/.test(line)};
}

// The text that finishes an action's words up to its next argument, or null if the typed
// tokens (from actionBeforeCursor) don't fit it. The text ends with a space only if more
// of the action's words come after that argument. So "propose" finishes as "propose:",
// and "say" finishes as "say".
function completion(words, tokens, partial) {
  if (tokens.length > words.length) return null;
  for (let i = 0; i < tokens.length; i++) {
    const word = words[i], token = tokens[i];
    if (partial && i === tokens.length - 1 ? !(word !== null && word.startsWith(token)) : word !== token) return null;
  }
  let i = tokens.length, text = partial ? words[i - 1].slice(tokens[i - 1].length) : "";
  const rest = [];
  while (i < words.length && words[i] !== null) rest.push(words[i++]);
  if (rest.length) text += (partial ? " " : "") + rest.join(" ");
  const moreWords = words.slice(i).some((word) => word !== null);
  if (moreWords && (rest.length || partial)) text += " ";
  else if (i === words.length && !partial && !rest.length) return null;
  return text;
}

// The actions that fit the text being typed before the cursor, or null if no action fits.
// The format is {typed, fits, at}. `typed` comes from actionBeforeCursor. Each entry in
// `fits` is {action, text}, and `text` comes from completion(). `at` is the number of the
// word or argument in the fitting actions that the cursor is at.
function fitsBeforeCursor() {
  useActionsHere();
  const typed = actionBeforeCursor();
  if (!typed || !typed.tokens.length) return null;
  const {tokens, partial} = typed;
  // An action can be used inside another one, like "print current rules". If no action
  // fits all of the typed tokens, try the tokens after each word.
  for (let k = 0; k < tokens.length; k++) {
    if (k > 0 && tokens[k] === null) continue;
    const fits = [];
    for (const action of actions) {
      const text = completion(action.words, tokens.slice(k), partial);
      if (text !== null) fits.push({action, text});
    }
    if (fits.length) return {typed, fits, at: tokens.length - k - (partial ? 1 : 0)};
  }
  return null;
}

// The state of Tab while Tab goes through the actions that fit. The format is
// {fits, chosen, start, lead, end, value}. The text from `start` to `end` is `lead` followed
// by the chosen action's text. `lead` is a space if one is needed. `value` is the editor's
// text after Tab typed, so that complete() can tell if anything else changed the text.
let cycle = null;
// The people who fit the text after "@", after Tab put one of them in place of the text.
// Pressing Tab again goes through the people who fit (see completeMention). The format is
// {start, end, fits, chosen}.
let mentionCycle = null;
export const isCycling = () => cycle !== null || mentionCycle !== null;
export function endCycle() { cycle = mentionCycle = null; }

// Complete the action being typed as far as all the fitting actions agree. If more than one
// action still fits, show the fitting actions. Pressing Tab again goes through the fitting
// actions, and `step` -1 goes backward. Returns whether any action fits.
export function complete(step = 1) {
  if (cycle && code.value === cycle.value && code.selectionStart === cycle.end) {
    // Skip actions that wouldn't change the typed text, like "join" after Tab typed "join"
    const n = cycle.fits.length, typed = code.value.slice(cycle.start, cycle.end);
    let i = cycle.chosen;
    for (let tries = 0; tries < n; tries++) {
      i = i < 0 && step < 0 ? n - 1 : (i + step + n) % n;
      if (cycle.lead + cycle.fits[i].text !== typed) break;
    }
    cycle.chosen = i;
    choose();
    return true;
  }
  cycle = null;
  if (completeMention(false, step)) return true;
  // Replace an :emoji: being typed with the only emoji that fits, or with the emoji that Tab
  // is at
  const word = emojiBeforeCursor();
  if (word) {
    const {start, fits} = word;
    if (fits.length === 1) {
      code.setSelectionRange(start, code.selectionStart);
      typeText(fits[0].text);
      updateHint();
    } else {
      cycle = {fits, at: -1, chosen: step > 0 ? 0 : fits.length - 1, start, end: code.selectionStart, lead: ""};
      choose();
    }
    return true;
  }
  const found = fitsBeforeCursor();
  if (!found) return false;
  const {typed, fits} = found;
  let common = fits[0].text;
  for (const {text} of fits) while (!text.startsWith(common)) common = common.slice(0, -1);
  if (fits.every((f) => f.text === common)) {
    if (common) typeText((typed.partial || typed.spaced ? "" : " ") + common);
    updateHint();
    return true;
  }
  cycle = {fits, at: found.at, chosen: -1, start: code.selectionStart, lead: typed.partial || typed.spaced ? "" : " "};
  if (common) {
    typeText(cycle.lead + common);
    cycle.end = code.selectionStart;
    cycle.value = code.value;
    showActions(fits.map((f) => f.action), found.at);
  } else {
    // The fitting actions don't agree on any text to type, so choose the first one, or
    // the last one for a negative `step`
    cycle.end = cycle.start;
    cycle.chosen = step > 0 ? 0 : fits.length - 1;
    choose();
  }
  return true;
}

// The person being typed after "@" before the cursor, outside of text and comments. The
// format is {start, fits, typed}. `start` is the index of the "@". `fits` are the people
// whose usernames or names start with the typed name, in the same format as the actions
// that fit, with their IDs. The match ignores case and spaces, so "alicea" fits "Alice
// Aardvark". Returns null if no one is being typed after "@", or if no one fits. A person
// who is already a reference (see refRanges in editor.js), like one who was just
// completed, isn't being typed.
function mentionBeforeCursor() {
  const start = code.selectionStart;
  if (start !== code.selectionEnd || !actionBeforeCursor()) return null;
  if (refRanges.some((r) => r.start < start && r.end >= start)) return null;
  const m = lineBeforeCursor().before.match(/(?:^|[\s(){}[\];:,])@([A-Za-z0-9_-]*)$/);
  if (!m) return null;
  const squashed = (name) => name.replace(/ /g, "").toLowerCase(), typed = squashed(m[1]);
  const fits = everyone().filter((id) => squashed(nameOf(id)).startsWith(typed)
    || squashed(fullNameOf(id)).startsWith(typed))
    .map((id) => ({action: {pattern: "@" + fullNameOf(id), game: true}, id,
      whole: squashed(nameOf(id)) === typed || squashed(fullNameOf(id)) === typed}))
    // Someone whose whole name was typed comes first, so @bob isn't completed as @bobby
    .sort((a, b) => b.whole - a.whole);
  return fits.length ? {start: start - m[1].length - 1, fits, typed} : null;
}

// Replace the text after "@" with the first person who fits the text. The person goes in
// as a reference that shows as "@" and their name (see refRanges in editor.js). With
// `typedOnly`, some text has to follow the "@". Returns false if no one fits. Otherwise,
// returns {whole}. `whole` is whether the typed text was the person's whole username or
// name. With a `step` from Tab, or -1 from Shift+Tab, completeMention shows the other
// people who fit, if any. Pressing Tab again puts the next person in place.
export function completeMention(typedOnly = false, step = 0) {
  const putting = (id, start) => {
    code.setSelectionRange(start, code.selectionStart);
    typeText("@" + fullNameOf(id));
    const range = personRange(id, start);
    addRanges([range]);
    return range.end;
  };
  const m = mentionCycle;
  if (step && m && code.selectionStart === m.end && refRanges.some((r) => r.start === m.start && r.end === m.end)) {
    m.chosen = (m.chosen + step + m.fits.length) % m.fits.length;
    m.end = putting(m.fits[m.chosen].id, m.start);
    showActions(m.fits.map((f) => f.action), -1, m.chosen);
    return {whole: false};
  }
  mentionCycle = null;
  const found = mentionBeforeCursor();
  if (!found || (typedOnly && !found.typed)) return false;
  const {start, fits: [{id, whole}]} = found;
  const end = putting(id, start);
  updateHint();
  if (step && found.fits.length > 1) {
    mentionCycle = {start, end, fits: found.fits, chosen: 0};
    showActions(found.fits.map((f) => f.action), -1, 0);
  }
  return {whole};
}

const wordBeforeCursor = () => mentionBeforeCursor() || emojiBeforeCursor();

// Replace the text that Tab typed before with the text of the action that Tab is at
function choose() {
  code.setSelectionRange(cycle.start, cycle.end);
  const text = cycle.lead + cycle.fits[cycle.chosen].text;
  if (text) typeText(text);
  else if (cycle.start !== cycle.end) deleteText(cycle.start, cycle.end);
  cycle.end = code.selectionStart;
  cycle.value = code.value;
  showActions(cycle.fits.map((f) => f.action), cycle.at, cycle.chosen);
}

// Show the actions that fit the text being typed, if only a few do
export function updateHint() {
  if (isCycling()) return;
  const word = wordBeforeCursor();
  if (word) return showActions(word.fits.map((f) => f.action), -1);
  const found = fitsBeforeCursor();
  showActions(found && found.fits.length <= 5 ? found.fits.map((f) => f.action) : [], found && found.at);
}

// Show some actions with each action's word or argument number `at` underlined. Mark the
// action numbered `chosen`.
function showActions(list, at, chosen = -1) {
  const box = $("completions"), MAX = 30;
  // Show the chosen action, even if it's far down the list
  const first = Math.max(0, chosen - MAX + 1);
  box.classList.toggle("hidden", !list.length);
  box.replaceChildren(...list.slice(first, first + MAX).map((action, i) => {
    const span = patternElement(action, at);
    span.classList.toggle("language", !action.game);
    span.classList.toggle("chosen", first + i === chosen);
    return span;
  }));
  if (list.length > first + MAX) {
    box.append(element("span", "more", `and ${list.length - first - MAX} more`));
  }
}
