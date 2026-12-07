import {escapeHTML} from "./lib/html.js";
import {referenceAt, referencesIn} from "./lib/references.js";
import {fullNameOf} from "./people.js";

// How the page shows references (see lib/references.js). The page keeps and sends a
// reference's text, and shows the reference as something else, like a person's name.

// The full names of some references, keyed by the references' text, like a proposal's
// title
const titles = new Map();
// Add some titles. If `all` is true, the entries are every title, and the page forgets the
// titles that it had.
export function setTitles(entries, all) {
  if (all) titles.clear();
  for (const [text, title] of entries) titles.set(text, title);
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
const EMOJI = {Proposal: "📝", Rule: "📜"};

// A reference as plain text, the way the page shows it. A person shows as "@" and their
// name, and a time as the date and time. Anything else shows
// as the reference's text without parentheses, with the emoji of its kind, like "📝
// Proposal 15". The full title shows where there's room, like when someone hovers over a
// thread's name in the list of threads (see fullTitle).
export function displayText(ref) {
  if (ref.kind === "Person" && typeof ref.args[0] === "string") return "@" + fullNameOf(ref.args[0]);
  // A private event, like a direct message, shows as its number in its owner's scope
  if (ref.kind === "Private" && typeof ref.args[1] === "number") return `✉️ ${ref.args[1]}`;
  if (ref.kind === "Timestamp" && typeof ref.args[0] === "number") {
    const date = new Date(ref.args[0] * 1000);
    if (!Number.isNaN(date.getTime())) return date.toLocaleString();
  }
  const name = ref.text.slice(1, -1);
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
