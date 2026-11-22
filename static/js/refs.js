import {escapeHTML} from "./dom.js";
import {fullNameOf} from "./people.js";
import {knownMessages} from "./messages.js";

// References (see lib/references.lua): calls of actions that are clickable, with arguments
// that are numbers or quoted text, like (Proposal 15), (Message 42) or
// (Person "guest:alice"). That text is what's kept and sent, and the page shows it as
// something else, like a person's name, which is an add-on: the text works without it.
// The server says what's clickable, as patterns with "$" for each argument, like
// "Proposal $" (see Sandbox:clickable_list). The kernel's are known before it does.
const LITERAL = String.raw`([0-9]+(?:\.[0-9]+)?|"[^"\n$]*")`;
const KERNEL = ["Person $", "Message $", "Timestamp $", "Rule $"];
let patterns = [];

// What's clickable, as a list of {stub, pattern, rule}
export function setClickables(list) {
  const all = new Set([...KERNEL, ...(Array.isArray(list) ? list : []).map((c) => c && c.pattern)]);
  patterns = [...all].filter((p) => typeof p === "string" && p).map((pattern) => {
    const parts = pattern.split(" ").map((p) => p === "$" ? LITERAL : p.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"));
    return {pattern, regex: new RegExp(String.raw`\(` + parts.join("[ \\t]+") + String.raw`\)`, "y")};
  });
}
setClickables([]);

// The reference at i in some text, as {text, length, kind, args}, where kind is the first
// word of its pattern, like "Proposal", and args are its arguments, as numbers and text,
// or null if there isn't one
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

// Every reference in some text, in order, like referenceAt gives them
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

// The message that some text starts with, which it replies to, as its number, and how long
// that is with the space after it, or null if it doesn't start with one
const REPLY = /^\(Message ([1-9][0-9]*)\)[ \t]*\n?/;
export function replyIn(text) {
  const m = REPLY.exec(text);
  return m && {id: Number(m[1]), length: m[0].length};
}

// What a quote of a message shows of what it says: its first line, without what it replies
// to, and with quotes of other messages left out, as text with references in it
const QUOTE_LENGTH = 100;
export function quoted(msg) {
  if (!msg) return "that isn't in the log";
  if (msg.censored !== undefined) return "(censored)";
  const reply = replyIn(msg.text);
  const text = (reply ? msg.text.slice(reply.length) : msg.text).split("\n")[0].replace(/\(Message [0-9]+\)/g, "…");
  return [...text].length > QUOTE_LENGTH ? [...text].slice(0, QUOTE_LENGTH).join("") + "…" : text;
}

// Who said a message, as a quote of it shows it: their name, or "Game", or "A message" if
// the log doesn't have it
export const quoteWho = (msg) => !msg ? "A message" : msg.from ? fullNameOf(msg.from) : "Game";

// What some references are called in full, by their text, like a proposal or a thread by
// its title, and what each thread is about (see threads.js)
const titles = new Map(), topics = new Map();
export function setTitles(entries, threadTopics = []) {
  titles.clear();
  for (const [text, title] of entries) titles.set(text, title);
  topics.clear();
  for (const [thread, topic] of threadTopics) topics.set(thread, topic);
}

// A reference's full title, with the references in it as they're shown, like "Proposal 7:
// give @alice 10 points", or undefined if it hasn't got one, which shows where there's room
// for it, like when its pill is hovered (see displayText)
export function fullTitle(text) {
  const title = titles.get(text);
  return title === undefined ? undefined : withDisplayText(title);
}

// The emoji that each kind of reference that has a page or a menu shows with, so they're
// told apart in running text
const EMOJI = {Proposal: "📝", Thread: "💬", Rule: "📜"};

// How a reference is written as plain text, as it's shown: a person as "@" and their name,
// a message as a quote of it, a time as the date and time, a thread as the discussion of
// what it's about, if it's about something, like "💬 Proposal 15 discussion", and anything
// else as itself, without its parentheses, with the emoji of its kind, like "📝 Proposal 15". (Its full title shows where there's room, like
// in the list of threads: see fullTitle.)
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

// Some text as HTML for the clipboard, with each reference as a span that says what it
// is, like <span data-ref='(Person "guest:alice")'>@Alice</span>, which pasting into the
// editor reads (see referencesFromHTML), and anything else reads as what's shown
export function referencesAsHTML(text, refs = referencesIn(text)) {
  let html = "", at = 0;
  for (const ref of refs) {
    html += escapeHTML(text.slice(at, ref.index))
      + `<span data-ref="${escapeHTML(ref.text)}">${escapeHTML(ref.display ?? displayText(ref))}</span>`;
    at = ref.index + ref.length;
  }
  return (html + escapeHTML(text.slice(at))).replace(/\n/g, "<br>");
}

// What some HTML from the clipboard says, as text in which each span that it marks as a
// reference (see referencesAsHTML) is the reference, or null if it marks none. A mark is
// only read if it's exactly a reference, since the HTML can come from anywhere.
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
