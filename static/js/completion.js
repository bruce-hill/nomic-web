import {$, element} from "./dom.js";
import {everyone, nameOf, fullNameOf} from "./people.js";
import {NOMSU_WORD, NOMSU_NUM} from "./nomsu.js";
import {code, typeText, deleteText, addRanges, personRange, refRanges} from "./editor.js";
import {actions, useActionsHere, patternElement} from "./actions.js";
import {emojiBeforeCursor} from "./emoji.js";

// The action being typed on the current line before the cursor, inside whatever parens,
// table, or list is open there, as {tokens, partial}: tokens is its words, with null for
// each argument, and partial is whether the last word is still being typed. Returns null
// if the cursor is in text or a comment.
const TYPED_WORD = /[^\s"`|(){}[\];:,$.#]+/y, TYPED_TEXT = /"[^"\n]*"|`[^`\n]*`/y;
const TYPED_NAME = /@[A-Za-z0-9_-]*/y;
function actionBeforeCursor() {
  const start = code.selectionStart;
  const line = code.value.slice(code.value.lastIndexOf("\n", start - 1) + 1, start);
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
    // An index, like the ".players" in "$game.players", is part of the argument before it
    else if (c === ".") i += 1 + (tokens[tokens.length - 1] === null ? match(NOMSU_WORD, i + 1) : 0);
    else if (/[0-9]/.test(c) && (n = match(NOMSU_NUM, i))) { tokens.push(null); i += n; }
    else { n = match(TYPED_WORD, i); tokens.push(line.substr(i, n)); i += n; partial = true; }
  }
  return {tokens, partial, spaced: !line || /\s$/.test(line)};
}

// What to type to finish an action's words up to its next argument, if what's been typed
// (from actionBeforeCursor) fits it, or null if it doesn't fit. It ends with a space only
// if more of the action's words come after that argument, so "propose" is finished as
// "propose:", and "say" as "say".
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

// The actions that fit what's being typed before the cursor, as {typed, fits, at}: typed
// is from actionBeforeCursor, fits is a list of {action, text}, where text is what
// completion() gives, and at is which of their words or arguments the cursor is at.
// Returns null if nothing fits.
function fitsBeforeCursor() {
  useActionsHere();
  const typed = actionBeforeCursor();
  if (!typed || !typed.tokens.length) return null;
  const {tokens, partial} = typed;
  // An action can be used inside another one, like "print current rules", so if nothing
  // fits all of what's been typed, try what comes after each word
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

// While Tab is going through the actions that fit, which ones they are, and where the
// text that Tab types goes: {fits, chosen, start, lead, end, value}. The text from start to
// end is lead (a space, if one's needed) and what the chosen action adds, and value is
// what the editor had then, to tell if anything else changed it.
let cycle = null;
// After Tab puts someone in place of what was typed after "@", the people who fit, which
// Tab again goes through (see completeMention): {start, end, fits, chosen}
let mentionCycle = null;
export const isCycling = () => cycle !== null || mentionCycle !== null;
export function endCycle() { cycle = mentionCycle = null; }

// Complete the action being typed, as far as all the actions that fit it agree, and show
// them if that leaves more than one. Pressing Tab again goes through them, or back with
// `step` -1. Returns whether any action fits.
export function complete(step = 1) {
  if (cycle && code.value === cycle.value && code.selectionStart === cycle.end) {
    // Skip actions that wouldn't change what's typed, like "join" after Tab typed "join"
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
  // An :emoji: being typed is replaced with the one that fits, or that Tab is at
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
    // Typing what they agree on wouldn't do anything, so go to the first one
    cycle.end = cycle.start;
    cycle.chosen = step > 0 ? 0 : fits.length - 1;
    choose();
  }
  return true;
}

// The person being typed before the cursor after "@", outside of text and comments, as
// {start, fits, typed}: start is where the "@" is, and fits are the people whose
// usernames or names start with what's typed (ignoring case, and spaces, so "alicea" fits
// "Alice Aardvark"), like the actions that fit, with their IDs. Returns null if no one is
// being typed after "@", or no one fits. A person who's already a reference (see
// refRanges in editor.js), like one that was just completed, isn't being typed.
function mentionBeforeCursor() {
  const start = code.selectionStart;
  if (start !== code.selectionEnd || !actionBeforeCursor()) return null;
  if (refRanges.some((r) => r.start < start && r.end >= start)) return null;
  const line = code.value.slice(code.value.lastIndexOf("\n", start - 1) + 1, start);
  const m = line.match(/(?:^|[\s(){}[\];:,])@([A-Za-z0-9_-]*)$/);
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

// Put the first person who fits what's being typed after "@" in its place, if there is
// one (and something is typed after the "@", if it has to be), as a reference that shows
// as "@" and their name (see refRanges in editor.js). Returns false if there isn't, or
// else {whole}, which is whether what was typed was all of their username or name. With
// a `step`, from Tab (or -1 from Shift+Tab), it shows who else fits, if anyone does, and
// Tab again puts the next one in their place.
export function completeMention(typedOnly = false, step = 0) {
  const putting = (id, start) => {
    code.setSelectionRange(start, code.selectionStart);
    typeText("@" + fullNameOf(id));
    addRanges([personRange(id, start)]);
    return start + 1 + fullNameOf(id).length;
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

// Type what the action that Tab is at adds, in place of what Tab typed before
function choose() {
  code.setSelectionRange(cycle.start, cycle.end);
  const text = cycle.lead + cycle.fits[cycle.chosen].text;
  if (text) typeText(text);
  else if (cycle.start !== cycle.end) deleteText(cycle.start, cycle.end);
  cycle.end = code.selectionStart;
  cycle.value = code.value;
  showActions(cycle.fits.map((f) => f.action), cycle.at, cycle.chosen);
}

// Show which actions fit what's being typed, if there are only a few
export function updateHint() {
  if (isCycling()) return;
  const word = wordBeforeCursor();
  if (word) return showActions(word.fits.map((f) => f.action), -1);
  const found = fitsBeforeCursor();
  showActions(found && found.fits.length <= 5 ? found.fits.map((f) => f.action) : [], found && found.at);
}

// Show some actions, with their word or argument number `at` underlined, and the one
// numbered `chosen` marked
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
