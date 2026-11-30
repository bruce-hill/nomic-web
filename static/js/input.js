import {$, element} from "./dom.js";
import {send} from "./connection.js";
import {on} from "./events.js";
import {thread} from "./threads.js";
import {NomsuEditor, forEditor} from "./editor.js";
import {updateHint} from "./completion.js";
import {quoteNode} from "./format.js";
import {showPage} from "./sidebar.js";
import {scrollToEnd} from "./log.js";
import {knownMessages, threadAddress} from "./messages.js";
import {messageReference, replyIn, referencesIn} from "./lib/references.js";
import {withDisplayText, referencesAsHTML} from "./refs.js";

// The chat's editor, where people type table talk and code to run (see editor.js). Enter
// sends finished text, and Ctrl+Up and Ctrl+Down go through the text sent before.
let history = [], historyPos = 0, draft = "";

// The editor (see NomsuEditor), which initInput makes
export let chat = null;

// The number of the message that the typed text replies to, or null. The message shows as
// a quote above the editor. The sent text starts with the message's reference, like
// "(Message 42) hi", and the page shows it as a reply.
let replyingTo = null;
export function replyTo(id) {
  replyingTo = id;
  const bar = $("reply-bar");
  bar.classList.toggle("hidden", id === null);
  if (id === null) return bar.replaceChildren();
  const cancel = element("button", "reply-cancel", "×");
  cancel.type = "button";
  cancel.title = "Don't reply to this";
  cancel.setAttribute("aria-label", "Don't reply to this");
  cancel.addEventListener("click", () => { replyTo(null); chat.area.focus(); });
  bar.replaceChildren("Replying to", quoteNode(id, messageReference(id)), cancel);
}

// Some text for the editor, without the reply at the text's start. The text can start with a
// message to reply to, like the text that a rule's button fills in or previously sent text.
// withoutReply sets the editor to reply to that message, or to no message.
function withoutReply(text) {
  const reply = replyIn(text);
  replyTo(reply ? reply.id : null);
  return reply ? text.slice(reply.length) : text;
}

// Put some text in the editor in place of the editor's text. Undo brings the old text
// back. If the text is only a message to reply to, editAgain keeps the editor's text and
// only sets the reply. References in the text show as they do elsewhere, like people as
// their names (see forEditor). The home page has no editor, so a button there goes to the
// thread of the first message that the text names, and fills in the editor on that page.
function editAgain(text) {
  if (!thread) {
    const named = referencesIn(text).find((ref) => ref.kind === "Message");
    const msg = named && knownMessages.get(Number(named.args[0]));
    if (!msg || !msg.thread) return;
    window.addEventListener("hashchange", () => editAgain(text), {once: true});
    location.hash = threadAddress(msg.thread);
    return;
  }
  const reply = replyIn(text);
  if (reply && reply.length === text.length) {
    replyTo(reply.id);
    return chat.area.focus();
  }
  const shown = forEditor(withoutReply(text));
  chat.area.focus();
  chat.area.select();
  chat.typeText(shown.text);
  chat.addRanges(shown.ranges, 0, true);
  updateHint(chat);
}

// Send code or table talk to run, from the editor or from a panel's button. Returns
// whether the text was sent. Only you see code that you run and its output. Table talk
// can reply to a message by the message's number. The message's reference goes at the
// start of the sent text.
function run(text, reply = null) {
  if (!text.trim()) return false;
  const sent = reply === null ? text : `${messageReference(reply)} ${text}`;
  if (!send(sent, thread)) return false;
  scrollToEnd();
  if (history[history.length - 1] !== sent) history.push(sent);
  historyPos = history.length;
  return true;
}

function submit() {
  if (!run(chat.text().trimEnd(), replyingTo)) return;
  // The log shows the result of the sent text
  showPage("chat");
  chat.setText("");
  replyTo(null);
  updateHint(chat);
}

// Ctrl+Up and Ctrl+Down put earlier sent text in the editor. Going past the last sent
// text brings back the text that was being typed. Returns whether the key went through
// the history.
function goThroughHistory(e) {
  if (!(e.ctrlKey || e.metaKey) || (e.key !== "ArrowUp" && e.key !== "ArrowDown")) return false;
  e.preventDefault();
  if (historyPos === history.length) {
    draft = replyingTo === null ? chat.text() : `${messageReference(replyingTo)} ${chat.text()}`;
  }
  historyPos = Math.max(0, Math.min(history.length, historyPos + (e.key === "ArrowUp" ? -1 : 1)));
  chat.setText(withoutReply(historyPos === history.length ? draft : history[historyPos]));
  return true;
}

export function initInput() {
  on("run code", (text) => run(text));
  on("edit code", editAgain);
  on("welcome", () => $("send").disabled = false);
  on("closed", () => $("send").disabled = true);
  chat = new NomsuEditor({
    area: $("code"), highlight: $("code-hl"), hints: $("completions"), submitOnEnter: true,
    onSubmit: submit, onKeydown: goThroughHistory,
  });
  $("editor").addEventListener("submit", (e) => { e.preventDefault(); submit(); chat.area.focus(); });

  // Text copied from the page has references (see lib/references.js) in two forms. The
  // plain text has the references as they're shown, like "@Alice Aardvark". The HTML also
  // marks each reference with its text, and pasting into an editor reads those marks. A
  // selection includes the references' hidden text (see referenceNode in format.js).
  // Code, like a proposal's, is copied as plain text unchanged, since that text is what
  // runs. An editor copies its own text (see NomsuEditor.copy).
  document.addEventListener("copy", (e) => {
    if (e.target.closest && e.target.closest("textarea, input")) return;
    const selection = document.getSelection(), text = String(selection);
    if (!referencesIn(text).length) return;
    const inCode = (node) => node && (node.nodeType === Node.ELEMENT_NODE ? node : node.parentElement)
      ?.closest("pre, code");
    e.preventDefault();
    const asCode = inCode(selection.anchorNode) && inCode(selection.focusNode);
    e.clipboardData.setData("text/plain", asCode ? text : withDisplayText(text));
    e.clipboardData.setData("text/html", referencesAsHTML(text));
  });
}
