// References (see lib/references.lua) are calls of clickable actions whose arguments are
// numbers or quoted text, like (Proposal 15), (Message 42) or (Person "guest:alice"). The
// page keeps and sends a reference's text. The page shows a reference as something else,
// like a person's name, but that display is an add-on, and the text works without it (see
// refs.js). The server says which actions are clickable, as patterns with "$" for each
// argument, like "Proposal $" (see Sandbox:clickable_list). The page knows the kernel's
// clickable actions before the server says.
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

// The reference at i in some text, or null. The format is {text, length, kind, args,
// index}. `kind` is the first word of the reference's pattern, like "Proposal". `args`
// are the reference's arguments as numbers and text. `index` is i.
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

// A person as a reference, like (Person "guest:alice"). The ID has to fit in quotes (see
// references.lua).
export const personReference = (id) => `(Person "${id}")`;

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
// in it. The quote shows the message's first line, without the reply at the start.
// References to other messages become "…".
const QUOTE_LENGTH = 100;
export function quoted(msg) {
  if (!msg) return "that isn't in the log";
  if (msg.censored !== undefined) return "(hidden)";
  const reply = replyIn(msg.text);
  const text = (reply ? msg.text.slice(reply.length) : msg.text).split("\n")[0].replace(/\(Message [0-9]+\)/g, "…");
  return [...text].length > QUOTE_LENGTH ? [...text].slice(0, QUOTE_LENGTH).join("") + "…" : text;
}
