import {escapeHTML} from "./dom.js";
import {fullNameOf} from "./people.js";
import {knownMessages} from "./messages.js";

// References (see lib/references.lua) are calls of clickable actions whose arguments are
// numbers or quoted text, like (Proposal 15), (Message 42) or (Person "guest:alice"). The
// page keeps and sends a reference's text. The page shows a reference as something else,
// like a person's name, but that display is an add-on, and the text works without it. The
// server says which actions are clickable, as patterns with "$" for each argument, like
// "Proposal $" (see Sandbox:clickable_list). The page knows the kernel's clickable
// actions before the server says.
const LITERAL = String.raw`([0-9]+(?:\.[0-9]+)?|"[^"\n$]*")`;
const KERNEL = ["Person $", "Message $", "Timestamp $", "Rule $"];
let patterns = [];

// Set the clickable actions. The list's format is [{stub, pattern, rule}].
export function setClickables(list) {
  const all = new Set([...KERNEL, ...(Array.isArray(list) ? list : []).map((c) => c && c.pattern)]);
  patterns = [...all].filter((p) => typeof p === "string" && p).map((pattern) => {
    const parts = pattern.split(" ").map((p) => p === "$" ? LITERAL : p.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"));
    return {pattern, regex: new RegExp(String.raw`\(` + parts.join("[ \\t]+") + String.raw`\)`, "y")};
  });
}
setClickables([]);

// The reference at i in some text, or null. The format is {text, length, kind, args, index}.
// `kind` is the first word of the reference's pattern, like "Proposal". `args` are the
// reference's arguments as numbers and text. `index` is i.
export function referenceAt(text, i) {
  if (text[i] !== "(") return null;
  for (const {pattern, regex} of patterns) {
    regex.lastIndex = i;
    const m = regex.exec(text);
    if (!m) continue;
    const args = m.slice(1).map((arg) => arg.startsWith('"') ? arg.slice(1, -1) : Number(arg));
    return {text: m[0], length: m[0].length, kind: pattern.split(" ")[0], args, index: i};
  }
  return null;
}

// Every reference in some text in order, in referenceAt's format
export function referencesIn(text) {
  const found = [];
  for (let i = text.indexOf("("); i >= 0; i = text.indexOf("(", i + 1)) {
    const ref = referenceAt(text, i);
    if (ref) {
      found.push(ref);
      i += ref.length - 1;
    }
  }
  return found;
}

// A message as a reference, like "(Message 42)"
export const messageReference = (id) => `(Message ${id})`;

// The message that some text replies to, or null if the text doesn't start with a
// message. The format is {id, length}. `id` is the message's number. `length` is the
// length of the message's reference with the whitespace after it.
const REPLY = /^\(Message ([1-9][0-9]*)\)[ \t]*\n?/;
export function replyIn(text) {
  const m = REPLY.exec(text);
  return m && {id: Number(m[1]), length: m[0].length};
}

// The part of a message's text that a quote of the message shows, as text with references
// in it. The quote shows the message's first line, without the reply at the start. References
// to other messages become "…".
const QUOTE_LENGTH = 100;
export function quoted(msg) {
  if (!msg) return "that isn't in the log";
  if (msg.censored !== undefined) return "(censored)";
  const reply = replyIn(msg.text);
  const text = (reply ? msg.text.slice(reply.length) : msg.text).split("\n")[0].replace(/\(Message [0-9]+\)/g, "…");
  return [...text].length > QUOTE_LENGTH ? [...text].slice(0, QUOTE_LENGTH).join("") + "…" : text;
}

// The author of a message, as a quote shows it. The author is the person's name, or
// "Game", or "A message" if the log doesn't have the message.
export const quoteWho = (msg) => !msg ? "A message" : msg.from ? fullNameOf(msg.from) : "Game";

// The full names of some references, keyed by the references' text, like a proposal's or a
// thread's title. `topics` has each thread's topic (see threads.js).
const titles = new Map(), topics = new Map();
export function setTitles(entries, threadTopics = []) {
  titles.clear();
  for (const [text, title] of entries) titles.set(text, title);
  topics.clear();
  for (const [thread, topic] of threadTopics) topics.set(thread, topic);
}

// A reference's full title, with the title's references as they're shown, like "Proposal
// 7: give @alice 10 points". Returns undefined if the reference has no title. The full
// title shows where there's room for it, like when someone hovers over the reference's
// pill (see displayText).
export function fullTitle(text) {
  const title = titles.get(text);
  return title === undefined ? undefined : withDisplayText(title);
}

// The emoji for each kind of reference that has a page or a menu. The emoji set the kinds
// apart in running text.
const EMOJI = {Proposal: "📝", Thread: "💬", Rule: "📜"};

// A reference as plain text, the way the page shows it. A person shows as "@" and their
// name, a message as a quote of it, and a time as the date and time. A thread with a
// topic shows as the topic's discussion, like "💬 Proposal 15 discussion". Anything else
// shows as the reference's text without parentheses, with the emoji of its kind, like "📝
// Proposal 15". The full title shows where there's room, like in the list of threads (see
// fullTitle).
export function displayText(ref) {
  if (ref.kind === "Person" && typeof ref.args[0] === "string") return "@" + fullNameOf(ref.args[0]);
  if (ref.kind === "Message") {
    const msg = knownMessages.get(ref.args[0]);
    return `“${msg && msg.from ? "@" : ""}${quoteWho(msg)}: ${withDisplayText(quoted(msg))}”`;
  }
  if (ref.kind === "Timestamp" && typeof ref.args[0] === "number") {
    const date = new Date(ref.args[0] * 1000);
    if (!Number.isNaN(date.getTime())) return date.toLocaleString();
  }
  const topic = ref.kind === "Thread" && topics.get(ref.text), about = topic && referenceAt(topic, 0);
  const name = about ? `${about.text.slice(1, -1)} discussion` : ref.text.slice(1, -1);
  return EMOJI[ref.kind] ? `${EMOJI[ref.kind]} ${name}` : name;
}

// Some text with each reference written as it's shown (see displayText)
export function withDisplayText(text) {
  let out = "", at = 0;
  for (const ref of referencesIn(text)) {
    out += text.slice(at, ref.index) + displayText(ref);
    at = ref.index + ref.length;
  }
  return out + text.slice(at);
}

// Some text as HTML for the clipboard. Each reference becomes a span that marks it, like
// <span data-ref='(Person "guest:alice")'>@Alice</span>. Pasting into the editor reads
// the marks (see referencesFromHTML). Other programs read the shown text.
export function referencesAsHTML(text, refs = referencesIn(text)) {
  let html = "", at = 0;
  for (const ref of refs) {
    html += escapeHTML(text.slice(at, ref.index))
      + `<span data-ref="${escapeHTML(ref.text)}">${escapeHTML(ref.display ?? displayText(ref))}</span>`;
    at = ref.index + ref.length;
  }
  return (html + escapeHTML(text.slice(at))).replace(/\n/g, "<br>");
}

// The text in some HTML from the clipboard, with each span that marks a reference (see
// referencesAsHTML) replaced by the reference. Returns null if the HTML marks no
// references. referencesFromHTML only reads a mark that's exactly a reference, since the
// HTML can come from anywhere.
export function referencesFromHTML(html) {
  const doc = new DOMParser().parseFromString(html, "text/html");
  if (!doc.body.querySelector("[data-ref]")) return null;
  let text = "";
  const walk = (node) => {
    if (node.nodeType === Node.TEXT_NODE) return void (text += node.nodeValue);
    if (node.nodeType !== Node.ELEMENT_NODE) return;
    const ref = node.dataset.ref;
    const found = ref !== undefined && referenceAt(ref, 0);
    if (found && found.length === ref.length) return void (text += ref);
    if (node.tagName === "BR") return void (text += "\n");
    const block = /^(DIV|P|LI|PRE|H[1-6]|TR)$/.test(node.tagName);
    if (block && text && !text.endsWith("\n")) text += "\n";
    node.childNodes.forEach(walk);
  };
  walk(doc.body);
  return text;
}
