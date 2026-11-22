import {element} from "./dom.js";
import {personNode, hueOf} from "./people.js";
import {highlightNomsu} from "./nomsu.js";
import {knownMessages, messageRowOf} from "./messages.js";
import {referenceAt, referencesIn, quoted, quoteWho, displayText, fullTitle} from "./refs.js";
import {openMenu, menuOnHover} from "./menus.js";
import {threadAddress} from "./threads.js";

// Light formatting for messages, including table talk. The formats are `code`, fenced code
// blocks, *bold*, /italic/, _underline_, [links](https://example.com), bare links, and
// references like (Person "guest:alice"). A fenced code block that starts with ```nomsu is
// highlighted. The markers of *bold*, /italic/, and _underline_ only count at the edges of
// words, so the formatting leaves 2*3*4, and/or, and snake_case as they are. Emphasis doesn't
// continue past the end of a line.
const FENCE = /^\s*```([\w-]*)\s*$/, FENCE_END = /^\s*```\s*$/;
export function formatMessage(text) {
  const out = document.createDocumentFragment(), lines = text.split("\n");
  let plain = [];
  const flush = () => { if (plain.length) out.append(...formatInline(plain.join("\n"))); plain = []; };
  for (let i = 0; i < lines.length; i++) {
    const open = lines[i].match(FENCE);
    if (!open) { plain.push(lines[i]); continue; }
    // A block that isn't closed continues to the end of the message, like when a long message
    // is cut short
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

// The node that shows a reference (see refs.js). A person shows as their name, a message
// as a quote of it, and a time as how long ago it was. Anything else that's clickable
// shows as a pill. Clicking or hovering over the pill opens the reference's menu. Each
// node keeps the reference's text for selecting and copying (see the copy handler in
// input.js). Each node also has the reference's text as data-ref.
function referenceNode(ref) {
  const [arg] = ref.args;
  let node;
  if (ref.kind === "Person" && typeof arg === "string") node = personNode(arg, ref.text);
  else if (ref.kind === "Message" && Number.isInteger(arg)) node = quoteNode(arg, ref.text);
  else if (ref.kind === "Timestamp" && typeof arg === "number") node = relativeTime(arg, ref.text);
  else if (ref.kind === "Thread" && Number.isInteger(arg)) {
    // A thread is a link to its page. The link shows the thread's title.
    node = element("a", "ref-pill thread-link");
    node.href = threadAddress(ref.text);
    node.append(element("span", "ref-name", displayText(ref)), rawText(ref.text));
  } else {
    // A span that acts like a button. A button's text can't be selected, so the reference in
    // a button couldn't be copied.
    node = element("span", "ref-pill");
    node.tabIndex = 0;
    node.setAttribute("role", "button");
    node.append(element("span", "ref-name", displayText(ref)), rawText(ref.text));
    node.setAttribute("aria-haspopup", "dialog");
    node.addEventListener("click", () => openMenu(ref.text, node));
    node.addEventListener("keydown", (e) => {
      if (e.key !== "Enter" && e.key !== " ") return;
      e.preventDefault();
      openMenu(ref.text, node);
    });
    menuOnHover(node, ref.text);
  }
  node.dataset.ref = ref.text;
  node.dataset.kind = ref.kind;
  // Hovering over the node shows the reference's full title, if it has one
  const title = fullTitle(ref.text);
  if (title !== undefined && !node.title) node.title = title;
  return node;
}

// Update the pills in the page, like a proposal's pill, to show their current names and
// titles. renameReferences runs after the titles change (see setTitles in refs.js), like
// when someone revises a proposal.
export function renameReferences() {
  for (const node of document.querySelectorAll(".ref-pill[data-ref]")) {
    const ref = referenceAt(node.dataset.ref, 0), name = node.querySelector(":scope > .ref-name");
    if (!ref || !name) continue;
    name.textContent = displayText(ref);
    const title = fullTitle(ref.text);
    if (title === undefined) node.removeAttribute("title");
    else node.title = title;
  }
}

// The hidden text of a reference. The text is in the page so that selections include it.
function rawText(raw) {
  const span = element("span", "raw", raw);
  span.setAttribute("aria-hidden", "true");
  return span;
}

// A quote of a message, by its number. The quote shows the message's author and the start
// of its text. Clicking the quote scrolls to the message, if it's still in the log. A
// quote of a message that the server didn't send the page says that the message isn't in
// the log. `raw` is the quote's reference.
export function quoteNode(id, raw) {
  const msg = knownMessages.get(id), node = element("button", "quote");
  node.type = "button";
  node.dataset.id = id;
  node.dataset.ref = raw;
  if (msg && msg.from) node.style.setProperty("--hue", hueOf(msg.from));
  const who = element("span", "quote-who", quoteWho(msg));
  const said = element("span", "quote-text");
  said.append(...withReferences(quoted(msg)));
  node.append(who, said, rawText(raw));
  node.title = msg ? "Go to this message" : "This message isn't in the log";
  node.addEventListener("click", () => {
    const row = messageRowOf(id);
    if (!row) return;
    row.scrollIntoView({block: "center", behavior: "smooth"});
    row.classList.remove("flash");
    void row.offsetWidth;
    row.classList.add("flash");
  });
  return node;
}

// A time in seconds since 1970, shown as how long ago it was. Hovering shows the time
// itself. keepTimesFresh keeps the "how long ago" text up to date. A time too far away to
// be a date shows as its reference. `raw` is the time's reference.
function relativeTime(seconds, raw) {
  const date = new Date(seconds * 1000);
  if (Number.isNaN(date.getTime())) return element("span", null, raw);
  const node = element("time", "relative");
  node.append(element("span", "when", formatRelative(seconds)), rawText(raw));
  node.dateTime = date.toISOString();
  node.title = date.toLocaleString();
  node.dataset.seconds = String(seconds);
  return node;
}
function keepTimesFresh() {
  for (const node of document.querySelectorAll("time.relative > .when")) {
    node.textContent = formatRelative(Number(node.parentNode.dataset.seconds));
  }
}
setInterval(keepTimesFresh, 30000);

const INLINE_CODE = /`([^`\n]+)`/y;
const LINK = /\[([^\]\n]+)\]\((https?:\/\/[^\s()]+(?:\([^\s()]*\)[^\s()]*)*)\)/y;
const BARE_LINK = /https?:\/\/[^\s<>"`]+/y;
const EMPHASIS = {"*": "strong", "/": "em", "_": "u"};
// The characters that can come before a marker that starts emphasis, like *bold*, and
// after a marker that ends it. The start or end of the text and other kinds of markers
// count too.
const BEFORE_EMPHASIS = /[\s([{"']/, AFTER_EMPHASIS = /[\s.,;:!?)\]}"'-]/;
const MAX_EMPHASIS = 1000; // characters, so that long lines of markers don't take long

function linkElement(url, label) {
  const a = element("a", null, label);
  a.href = url;
  a.target = "_blank";
  a.rel = "noopener noreferrer nofollow";
  return a;
}

// The code, link, or reference at i in some text, or null. The format is {length, node}.
// formatInline doesn't look for formatting inside code, links, and references, and emphasis
// can't end inside them.
function formattedAt(text, i) {
  const match = (re) => { re.lastIndex = i; return re.exec(text); };
  let m;
  if (text[i] === "`" && (m = match(INLINE_CODE))) {
    return {length: m[0].length, node: element("code", null, m[1])};
  }
  if (text[i] === "(" && (m = referenceAt(text, i))) return {length: m.length, node: referenceNode(m)};
  if (text[i] === "[" && (m = match(LINK))) return {length: m[0].length, node: linkElement(m[2], m[1])};
  if (text[i] === "h" && (i === 0 || /\W/.test(text[i - 1])) && (m = match(BARE_LINK))) {
    // A link doesn't include punctuation at its end, like a period or an unopened ")"
    let url = m[0];
    for (;;) {
      if (/[.,;:!?'"*_]$/.test(url)) url = url.slice(0, -1);
      else if (url.endsWith(")") && url.split("(").length < url.split(")").length) url = url.slice(0, -1);
      else break;
    }
    if (/^https?:\/\/./.test(url)) return {length: url.length, node: linkElement(url, url)};
  }
  return null;
}

// The *bold*, /italic/, or _underlined_ text at i, or null. The format is {length, node}.
// `budget` comes from formatInline.
function emphasisAt(text, i, budget) {
  const marker = text[i], tag = EMPHASIS[marker];
  if (!tag) return null;
  const isMarker = (c) => c !== marker && c in EMPHASIS;
  if (i > 0 && !BEFORE_EMPHASIS.test(text[i - 1]) && !isMarker(text[i - 1])) return null;
  if (!text[i + 1] || /\s/.test(text[i + 1]) || text[i + 1] === marker) return null;
  for (let k = i + 1; k < text.length && k - i < MAX_EMPHASIS && text[k] !== "\n"; k++) {
    if (--budget.lookahead < 0) return null;
    const skip = formattedAt(text, k);
    if (skip) { k += skip.length - 1; continue; }
    if (text[k] === marker && k > i + 1 && !/\s/.test(text[k - 1])
        && (k + 1 === text.length || AFTER_EMPHASIS.test(text[k + 1]) || isMarker(text[k + 1]))) {
      const node = element(tag);
      node.append(...formatInline(text.slice(i + 1, k), budget));
      return {length: k - i + 1, node};
    }
  }
  return null;
}

// A list of nodes that show some plain text and the text's references
export function withReferences(text) {
  const nodes = [];
  let start = 0;
  for (const ref of referencesIn(text)) {
    nodes.push(document.createTextNode(text.slice(start, ref.index)), referenceNode(ref));
    start = ref.index + ref.length;
  }
  nodes.push(document.createTextNode(text.slice(start)));
  return nodes;
}

// A list of nodes that show some formatted text without code blocks. budget.lookahead is the
// number of characters that emphasisAt can still look through to find where emphasis ends.
// Each marker can look up to MAX_EMPHASIS characters ahead. Without the budget, text with many
// unclosed markers, like "*a *a *a ...", would take a third of a second for 64KB in every
// player's browser. After the budget runs out, formatInline leaves the remaining markers as
// they are. The text inside emphasis gets the budget that's left from the outer text.
export function formatInline(text, budget = {lookahead: 10 * text.length + 10 * MAX_EMPHASIS}) {
  const nodes = [];
  let plain = "", i = 0;
  while (i < text.length) {
    const found = formattedAt(text, i) || emphasisAt(text, i, budget);
    if (!found) { plain += text[i++]; continue; }
    if (plain) nodes.push(document.createTextNode(plain));
    plain = "";
    nodes.push(found.node);
    i += found.length;
  }
  if (plain) nodes.push(document.createTextNode(plain));
  return nodes;
}

// How long ago a time in seconds since 1970 was, or how long until it comes. The text
// uses the largest unit that fits and the browser's language, like "3 hours ago", "in 5
// minutes" or "yesterday".
const UNITS = [["year", 31536000], ["month", 2592000], ["week", 604800], ["day", 86400], ["hour", 3600],
  ["minute", 60]];
const RELATIVE = new Intl.RelativeTimeFormat(undefined, {numeric: "auto"});
function formatRelative(seconds, now = Date.now() / 1000) {
  const unit = UNITS.find(([, size]) => Math.abs(now - seconds) >= size);
  if (!unit) return RELATIVE.format(0, "second");
  return RELATIVE.format(Math.trunc((seconds - now) / unit[1]), unit[0]);
}
