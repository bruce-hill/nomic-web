import {element} from "./dom.js";
import {knownNames, PERSON_TEXT, personNode, mentionNode} from "./people.js";
import {highlightNomsu, MENTION} from "./nomsu.js";

// Light formatting for messages, which include table talk: `code`, fenced code blocks
// (highlighted if they start with ```nomsu), *bold*, /italic/, _underline_,
// [links](https://example.com), bare links, @names, and people (see people.js). The
// markers of *bold* and the others only count at the edges of words, so 2*3*4, and/or,
// and snake_case are left as they are, and they don't go past the end of a line.
const FENCE = /^\s*```([\w-]*)\s*$/, FENCE_END = /^\s*```\s*$/;
export function formatMessage(text) {
  const out = document.createDocumentFragment(), lines = text.split("\n");
  let plain = [];
  const flush = () => { if (plain.length) out.append(...formatInline(plain.join("\n"))); plain = []; };
  for (let i = 0; i < lines.length; i++) {
    const open = lines[i].match(FENCE);
    if (!open) { plain.push(lines[i]); continue; }
    // A block that isn't closed goes to the end, like when a long message is cut short
    let end = i + 1;
    while (end < lines.length && !FENCE_END.test(lines[end])) end++;
    flush();
    const pre = element("pre", "fenced"), code = lines.slice(i + 1, end).join("\n");
    if (open[1] === "nomsu") pre.innerHTML = highlightNomsu(code);
    else pre.textContent = code;
    out.append(pre);
    i = end;
  }
  flush();
  return out;
}

const INLINE_CODE = /`([^`\n]+)`/y;
const LINK = /\[([^\]\n]+)\]\((https?:\/\/[^\s()]+(?:\([^\s()]*\)[^\s()]*)*)\)/y;
const BARE_LINK = /https?:\/\/[^\s<>"`]+/y;
const EMPHASIS = {"*": "strong", "/": "em", "_": "u"};
// What can come before a marker that starts *bold* (or the others), and after one that ends
// it, other than the start or end of the text or another kind of marker
const BEFORE_EMPHASIS = /[\s(\[{"']/, AFTER_EMPHASIS = /[\s.,;:!?)\]}"'-]/;
const MAX_EMPHASIS = 1000; // characters, so that long lines of markers don't take long
// How many more characters emphasisAt can look through for where *bold* (or the others)
// ends, while formatting one text. Each marker can look up to MAX_EMPHASIS ahead, so text
// with many markers that aren't closed, like "*a *a *a ...", would take a while (a third of
// a second for 64KB, in every player's browser). Past this, markers are left as they are.
let lookahead = 0, depth = 0;

function linkElement(url, label) {
  const a = element("a", null, label);
  a.href = url;
  a.target = "_blank";
  a.rel = "noopener noreferrer nofollow";
  return a;
}

// The code, link, @name or person at i in some text, as {length, node}, or null if there isn't one.
// Formatting inside these isn't looked for, and *bold* (and the others) can't end in them.
function formattedAt(text, i) {
  const match = (re) => { re.lastIndex = i; return re.exec(text); };
  let m;
  if (text[i] === "`" && (m = match(INLINE_CODE))) {
    return {length: m[0].length, node: element("code", null, m[1])};
  }
  if (text.startsWith("𓊆", i) && (m = match(PERSON_TEXT))) return {length: m[0].length, node: personNode(m[1], m[0])};
  if (text[i] === "[" && (m = match(LINK))) return {length: m[0].length, node: linkElement(m[2], m[1])};
  if (text[i] === "h" && (i === 0 || /\W/.test(text[i - 1])) && (m = match(BARE_LINK))) {
    // Punctuation at the end, like a period or a ")" that wasn't opened, isn't part of a link
    let url = m[0];
    for (;;) {
      if (/[.,;:!?'"*_]$/.test(url)) url = url.slice(0, -1);
      else if (url.endsWith(")") && url.split("(").length < url.split(")").length) url = url.slice(0, -1);
      else break;
    }
    if (/^https?:\/\/./.test(url)) return {length: url.length, node: linkElement(url, url)};
  }
  if (text[i] === "@" && (i === 0 || /[^A-Za-z0-9_-]/.test(text[i - 1])) && (m = match(MENTION))
      && knownNames.has(m[1])) {
    return {length: m[0].length, node: mentionNode(m[1], m[0])};
  }
  return null;
}

// The *bold*, /italic/, or _underlined_ text at i, as {length, node}, or null
function emphasisAt(text, i) {
  const marker = text[i], tag = EMPHASIS[marker];
  if (!tag) return null;
  const isMarker = (c) => c !== marker && c in EMPHASIS;
  if (i > 0 && !BEFORE_EMPHASIS.test(text[i - 1]) && !isMarker(text[i - 1])) return null;
  if (!text[i + 1] || /\s/.test(text[i + 1]) || text[i + 1] === marker) return null;
  for (let k = i + 1; k < text.length && k - i < MAX_EMPHASIS && text[k] !== "\n"; k++) {
    if (--lookahead < 0) return null;
    const skip = formattedAt(text, k);
    if (skip) { k += skip.length - 1; continue; }
    if (text[k] === marker && k > i + 1 && !/\s/.test(text[k - 1])
        && (k + 1 === text.length || AFTER_EMPHASIS.test(text[k + 1]) || isMarker(text[k + 1]))) {
      const node = element(tag);
      node.append(...formatInline(text.slice(i + 1, k)));
      return {length: k - i + 1, node};
    }
  }
  return null;
}

// Some plain text, with its people shown, as a list of nodes
export function withPeople(text) {
  const nodes = [];
  let start = 0;
  for (const m of text.matchAll(/𓊆([^𓊇\n]+)𓊇/gu)) {
    nodes.push(document.createTextNode(text.slice(start, m.index)), personNode(m[1], m[0]));
    start = m.index + m[0].length;
  }
  nodes.push(document.createTextNode(text.slice(start)));
  return nodes;
}

// Some text without code blocks, formatted, as a list of nodes
export function formatInline(text) {
  // Emphasis is formatted inside, with what's left of the outermost text's lookahead
  if (depth++ === 0) lookahead = 10 * text.length + 10 * MAX_EMPHASIS;
  try {
    const nodes = [];
    let plain = "", i = 0;
    while (i < text.length) {
      const found = formattedAt(text, i) || emphasisAt(text, i);
      if (!found) { plain += text[i++]; continue; }
      if (plain) nodes.push(document.createTextNode(plain));
      plain = "";
      nodes.push(found.node);
      i += found.length;
    }
    if (plain) nodes.push(document.createTextNode(plain));
    return nodes;
  } finally {
    depth--;
  }
}
