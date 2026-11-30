import {$, element} from "./dom.js";
import {on} from "./events.js";
import {sendDM, sendDMHistory, sendDMRead, sendDMReport, sendDMBlock} from "./connection.js";
import {myId, nameOf, fullNameOf, isKnown, everyone, hueOf, avatarNode, nameNode} from "./people.js";
import {personReference} from "./lib/references.js";
import {formatMessage, withReferences} from "./format.js";
import {timeElement} from "./log.js";
import {openMenu} from "./menus.js";
import {NomsuEditor} from "./editor.js";
import {updateHint} from "./completion.js";
import {showPage} from "./sidebar.js";
import {messagesAddress} from "./messages.js";
import {withDisplayText} from "./refs.js";

// Direct messages are private messages between two people. The server keeps them apart
// from the game (see lib/storage/direct_messages.lua), and the rules only decide who may
// message whom. The Messages page lists the people that you've exchanged messages with,
// and shows your messages with one of them beside the list. The address of the page is
// "#messages", and the address of your messages with a person is "#messages/" and the
// person's ID (see messagesAddress). The header's link to the page shows how many people
// sent you messages that you haven't read.

// The people that you've exchanged messages with, as the server sent them, by ID, with
// the latest conversation first. The format is {with, last, unread}. `last` is the
// conversation's last message as {seq, sender, time, text}, and `unread` is the number of
// messages from the other person that you haven't read.
let conversations = new Map();
// The IDs of the people that you blocked. Only you know about your blocks (see
// Game:dm_block).
let blocked = new Set();
// The messages that the page has of each conversation, by the other person's ID. The
// format is {messages, more, asked, loading}. `messages` maps the messages' numbers to
// the messages (see Game:dm_history). `more` is whether the conversation has older
// messages than the page has. `asked` is whether the page has asked for the latest page.
const histories = new Map();
// The ID of the person whose messages show, or null for the list alone
let current = null;
// The text that the editor sent last, until the server says whether the message went. A
// message that wasn't sent comes back to the editor.
let pending = null;
// The newest message of each conversation that the page told the server you've read
const readSent = new Map();
let editor = null;

const stateOf = (id) => {
  if (!histories.has(id)) histories.set(id, {messages: new Map(), more: false, asked: false, loading: false});
  return histories.get(id);
};

// The ID of the person in an address, "" for the list alone, or null if the address isn't
// for the Messages page. The address is the part after "#", decoded.
export function personInAddress(address) {
  const found = /^messages(?:\/(.+))?$/.exec(address);
  return found ? found[1] || "" : null;
}

// The number of conversations with messages that you haven't read, for the header
function unreadCount() {
  let count = 0;
  for (const conversation of conversations.values()) if (conversation.unread > 0) count++;
  return count;
}

function showUnreadCount() {
  const count = unreadCount(), badge = $("dm-unread");
  badge.textContent = count > 99 ? "99+" : String(count);
  badge.classList.toggle("hidden", count === 0);
  $("open-messages").title = count ? `Messages (${count} with unread messages)` : "Messages";
}

// A short time for a list's row, like "4:05 PM", or the date if it isn't today
function shortTime(milliseconds) {
  const date = new Date(milliseconds);
  if (date.toDateString() === new Date().toDateString()) {
    return date.toLocaleTimeString([], {hour: "numeric", minute: "2-digit"});
  }
  return date.toLocaleDateString([], {month: "short", day: "numeric"});
}

// A day's heading in a conversation, like "Today"
function dayName(milliseconds) {
  const date = new Date(milliseconds), now = new Date();
  if (date.toDateString() === now.toDateString()) return "Today";
  now.setDate(now.getDate() - 1);
  if (date.toDateString() === now.toDateString()) return "Yesterday";
  return date.toLocaleDateString([], {weekday: "long", month: "long", day: "numeric"});
}

// The list of conversations, the latest first. A conversation with unread messages is
// bold. The conversation that shows is the current page.
function showList() {
  const rows = [...conversations.values()].map((conversation) => {
    const {last, unread} = conversation, id = conversation.with;
    const row = element("a", "dm-row" + (unread > 0 ? " unread" : ""));
    row.href = messagesAddress(id);
    if (id === current) row.setAttribute("aria-current", "page");
    row.style.setProperty("--hue", hueOf(id));
    const picture = avatarNode(id), body = element("div", "dm-row-body"), head = element("div", "dm-row-head");
    const name = element("span", "name person-name", fullNameOf(id));
    name.dataset.id = id;
    const time = element("time", null, shortTime(last.time));
    time.dateTime = new Date(last.time).toISOString();
    head.append(name, time);
    const preview = element("div", "dm-preview", (last.sender === myId ? "You: " : "") + withDisplayText(last.text).replace(/\s+/g, " "));
    body.append(head, preview);
    row.append(picture, body);
    if (unread > 0) {
      const count = element("span", "dm-count", String(unread));
      count.setAttribute("aria-label", `${unread} unread`);
      row.append(count);
    }
    return row;
  });
  $("dm-list").replaceChildren(...(rows.length ? rows : [element("p", "dm-none",
    "You have no messages yet. Click a person's name, and then Message, to start one.")]));
}

// The messages of a conversation in chronological order
const sorted = (id) => [...stateOf(id).messages.values()].sort((a, b) => a.seq - b.seq);

const GROUP_MILLISECONDS = 5 * 60 * 1000;

// A row for a message. The row is the first of a group if `first`, and then it has the
// sender's picture and name. A later row has only the message's time.
function messageRow(message, first) {
  const row = element("div", "row chat" + (first ? " first" : ""));
  row.style.setProperty("--hue", hueOf(message.sender));
  row.dataset.seq = message.seq;
  const gutter = element("div", "gutter"), body = element("div", "body");
  if (first) {
    gutter.append(avatarNode(message.sender));
    const head = element("div", "head");
    head.append(nameNode(message.sender, "name"), timeElement(message.time / 1000));
    body.append(head);
  } else {
    gutter.append(timeElement(message.time / 1000));
  }
  const text = element("div", "text");
  text.append(formatMessage(message.text));
  body.append(text);
  row.append(gutter, body);
  // You can report a message that someone sent you
  if (message.sender !== myId) row.append(reportButton(message));
  return row;
}

// A button that opens the dialog to report a message. The button shows when the message's row
// is hovered (see button.message-menu in log.css).
function reportButton(message) {
  const button = element("button", "message-menu dm-report-button", "Report");
  button.type = "button";
  button.title = "Report this message";
  button.addEventListener("click", () => openReport(message));
  return button;
}

// The message that the dialog reports
let reporting = null;

function openReport(message) {
  reporting = message;
  $("dm-report-quote").replaceChildren(formatMessage(message.text));
  $("dm-report-note").value = "";
  $("dm-report-problem").classList.add("hidden");
  $("dm-report-send").disabled = false;
  $("dm-report").showModal();
}

function sendReport() {
  if (!reporting) return;
  if (!sendDMReport(current, reporting.seq, $("dm-report-note").value.trim())) {
    const problem = $("dm-report-problem");
    problem.textContent = "You're not connected, so that wasn't sent. Try again once you're back online.";
    problem.classList.remove("hidden");
    return;
  }
  $("dm-report-send").disabled = true;
}

// The server's answer to a report. If the report was made, close the dialog and say so
// above the editor. Otherwise, show the problem in the dialog.
function showDirectReported(person, problemText) {
  if (problemText) {
    const problem = $("dm-report-problem");
    problem.replaceChildren(...withReferences(problemText));
    problem.classList.remove("hidden");
    $("dm-report-send").disabled = false;
    return;
  }
  reporting = null;
  $("dm-report").close();
  if (person !== current) return;
  const notice = $("dm-notice");
  notice.textContent = "Reported. The people that the rules choose can now read the message and your note.";
  notice.classList.remove("hidden");
}

// Show the messages of the current conversation. The messages are in groups of messages
// from one person that come soon after each other, and a heading starts each day.
function showConversation() {
  const log = $("dm-log"), body = $("dm-log-body");
  const nodes = [], {more, asked} = stateOf(current);
  if (more) {
    const older = element("button", "older", "Show older messages");
    older.type = "button";
    older.disabled = stateOf(current).loading;
    older.addEventListener("click", () => askOlder(current));
    nodes.push(older);
  }
  let group = null, previous = null;
  for (const message of sorted(current)) {
    const newDay = !previous || new Date(previous.time).toDateString() !== new Date(message.time).toDateString();
    if (newDay) nodes.push(element("div", "dm-day", dayName(message.time)));
    const grouped = !newDay && previous.sender === message.sender && message.time - previous.time < GROUP_MILLISECONDS;
    const row = messageRow(message, !grouped);
    if (!grouped) {
      group = element("div", "group");
      nodes.push(group);
    }
    group.append(row);
    previous = message;
  }
  if (!nodes.length) {
    nodes.push(element("p", "dm-none", asked ? `No messages yet. Say hello to ${fullNameOf(current)}.` : "Loading…"));
  }
  body.replaceChildren(...nodes);
  // The log's scrolling starts at the bottom (see #dm-log in messages.css)
  log.scrollTop = 0;
}

// The text above the messages, and whether the editor is usable. A person who hasn't come
// to the game, or you, can't be messaged.
function messagable() {
  if (!isKnown(current)) return "That person hasn't come to the game.";
  if (current === myId) return "You can't message yourself.";
  return null;
}

// Show the conversation that the address names, or the list alone
function showPane() {
  $("messages").dataset.with = current === null ? "" : current;
  $("messages").toggleAttribute("data-open", current !== null);
  $("dm-empty").classList.toggle("hidden", current !== null);
  $("dm-open").classList.toggle("hidden", current === null);
  if (current === null) return;
  const why = messagable();
  const who = $("dm-who");
  who.replaceChildren(avatarNode(current), nameNode(current, "name"));
  who.style.setProperty("--hue", hueOf(current));
  const name = fullNameOf(current), blocking = blocked.has(current);
  const privacy = $("dm-privacy");
  if (why) privacy.textContent = why;
  else if (blocking) privacy.textContent = `You blocked ${name}. Neither of you can message the other. ${name} isn't notified.`;
  else privacy.textContent = `Only you and ${name} can see these messages. The rules can't read them.`;
  $("dm-editor").classList.toggle("hidden", !!why || blocking);
  $("dm-menu-button").classList.toggle("hidden", !!why);
  const block = $("dm-block");
  block.classList.toggle("hidden", !!why);
  block.textContent = blocking ? "Unblock" : "Block";
  block.title = blocking ? `Let ${name} and you message each other again` : `Stop messages between ${name} and you`;
  document.title = `${fullNameOf(current)} · Nomic.party`;
  if (why) return $("dm-log-body").replaceChildren();
  showConversation();
}

// Ask for the latest page of a conversation, or for the page before the oldest message
function ask(id, before) {
  const state = stateOf(id);
  if (state.loading || !sendDMHistory(id, before)) return;
  state.asked = state.loading = true;
}
function askOlder(id) {
  const oldest = sorted(id)[0];
  ask(id, oldest ? oldest.seq : undefined);
  if (id === current) showConversation();
}

// Tell the server that you read the current conversation, once the last message shows and
// you're looking at the page
function markRead() {
  if (current === null || document.hidden || !document.hasFocus() || $("messages").classList.contains("hidden")) return;
  const conversation = conversations.get(current);
  if (!conversation || !conversation.unread) return;
  const seq = conversation.last.seq;
  if (!stateOf(current).messages.has(seq) || (readSent.get(current) || 0) >= seq) return;
  if (sendDMRead(current, seq)) readSent.set(current, seq);
}

// Set the list of conversations (see Game:dm_list) and the people that you blocked (see
// Game:dm_blocks). A reconnect can leave the current conversation without messages that
// came in the meantime, so the page asks for its latest page again.
function setConversations(list, blockedIds) {
  conversations = new Map((Array.isArray(list) ? list : []).map((conversation) => [conversation.with, conversation]));
  const wasBlocking = current !== null && blocked.has(current);
  blocked = new Set(Array.isArray(blockedIds) ? blockedIds : []);
  showUnreadCount();
  showList();
  if (current !== null && wasBlocking !== blocked.has(current)) showPane();
  if (current !== null) {
    const conversation = conversations.get(current);
    if (conversation && !stateOf(current).messages.has(conversation.last.seq)) ask(current);
    markRead();
  }
}

// Add a message to a conversation (see Game:dm_send)
function addDirectMessage(person, message) {
  const state = stateOf(person);
  state.messages.set(message.seq, message);
  if (message.sender === myId) {
    pending = null;
    $("dm-problem").classList.add("hidden");
  }
  if (person === current) {
    showConversation();
    markRead();
  }
}

// Add a page of a conversation's older messages (see Game:dm_history)
function addDirectHistory(page) {
  const state = stateOf(page.with);
  state.loading = false;
  state.asked = true;
  state.more = !!page.more;
  for (const message of Array.isArray(page.messages) ? page.messages : []) state.messages.set(message.seq, message);
  if (page.with === current) {
    showConversation();
    markRead();
  }
}

// Show why a message wasn't sent, and put the message back in the editor
function showDirectProblem(person, text) {
  if (person !== current) return;
  const problem = $("dm-problem");
  problem.replaceChildren(...withReferences(text));
  problem.classList.remove("hidden");
  if (pending !== null && !editor.text().trim()) editor.setText(pending);
  pending = null;
}

// Show the people that match the search in the box that starts a message
function showMatches() {
  const search = $("dm-find").value.trim().toLowerCase();
  const people = everyone().filter((id) => id !== myId
    && (!search || nameOf(id).toLowerCase().includes(search) || fullNameOf(id).toLowerCase().includes(search)));
  people.sort((a, b) => fullNameOf(a).localeCompare(fullNameOf(b)));
  $("dm-matches").replaceChildren(...(people.length ? people.slice(0, 8).map((id) => {
    const link = element("a", "dm-match");
    link.href = messagesAddress(id);
    link.style.setProperty("--hue", hueOf(id));
    link.append(avatarNode(id), element("span", "name", fullNameOf(id)));
    return link;
  }) : [element("p", "dm-none", "Nobody matches.")]));
}

function toggleNew(open) {
  $("dm-picker").classList.toggle("hidden", !open);
  $("dm-new").setAttribute("aria-expanded", String(open));
  if (open) {
    $("dm-find").value = "";
    showMatches();
    $("dm-find").focus();
  }
}

// Show the page for an address like "messages/guest:alice". The address names the person
// whose messages show, or the list alone.
export function showMessages(address) {
  current = personInAddress(address) || null;
  $("dm-notice").classList.add("hidden");
  showPage("messages");
  toggleNew(false);
  showList();
  showPane();
  if (current === null) {
    document.title = "Messages · Nomic.party";
  } else if (!messagable()) {
    if (!stateOf(current).asked) ask(current);
    markRead();
    editor.area.focus();
  }
}

// Show the people's names again, like after the server sends the profiles. The page can
// get an address for a person before it has the person's profile.
function refreshMessages() {
  if ($("messages").classList.contains("hidden")) return;
  showList();
  showPane();
  if (current !== null && !messagable() && !stateOf(current).asked) ask(current);
  if (!$("dm-picker").classList.contains("hidden")) showMatches();
}

// The page isn't showing the Messages page now, so the title is the site's again
export function leftMessages() {
  current = null;
  document.title = "Nomic.party";
}

function submit() {
  const text = editor.text().trim();
  if (!text || current === null) return;
  if (!sendDM(current, text)) {
    const problem = $("dm-problem");
    problem.textContent = "You're not connected, so that wasn't sent. Try again once you're back online.";
    problem.classList.remove("hidden");
    return;
  }
  pending = text;
  $("dm-problem").classList.add("hidden");
  $("dm-notice").classList.add("hidden");
  editor.setText("");
  updateHint(editor);
}

export function initDirectMessages() {
  on("users", refreshMessages);
  on("welcome", () => $("dm-send").disabled = false);
  on("closed", () => $("dm-send").disabled = true);
  on("dm_list", (msg) => setConversations(msg.list, msg.blocked));
  on("dm", (msg) => addDirectMessage(msg.with, msg.message));
  on("dm_history", addDirectHistory);
  on("dm_problem", (msg) => showDirectProblem(msg.with, msg.text));
  on("dm_reported", (msg) => showDirectReported(msg.with, msg.problem));
  editor = new NomsuEditor({
    area: $("dm-code"), highlight: $("dm-code-hl"), hints: $("dm-completions"), submitOnEnter: true,
    onSubmit: submit,
  });
  $("dm-editor").addEventListener("submit", (e) => { e.preventDefault(); submit(); editor.area.focus(); });
  $("dm-report").querySelector("form").addEventListener("submit", (e) => { e.preventDefault(); sendReport(); });
  $("dm-report-cancel").addEventListener("click", () => $("dm-report").close());
  $("dm-new").addEventListener("click", () => toggleNew($("dm-picker").classList.contains("hidden")));
  $("dm-find").addEventListener("input", showMatches);
  $("dm-block").addEventListener("click", () => {
    if (current === null) return;
    const blocking = !blocked.has(current);
    if (blocking && !confirm(`Block ${fullNameOf(current)}? Neither of you will be able to message the other.`)) return;
    sendDMBlock(current, blocking);
  });
  // The person's menu has the rules' buttons, like proposing a ban (see
  // rules/25-direct-messages.nom)
  $("dm-menu-button").addEventListener("click", () => {
    if (current !== null) openMenu(personReference(current), $("dm-menu-button"));
  });
  window.addEventListener("focus", markRead);
  document.addEventListener("visibilitychange", markRead);
}
