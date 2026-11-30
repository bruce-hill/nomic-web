import {$, element} from "./dom.js";
import {myId, amAdmin, hueOf, mentionsMe, avatarNode, nameNode} from "./people.js";
import {formatMessage, withReferences, quoteNode} from "./format.js";
import {on, emit} from "./events.js";
import {send, sendRevert, sendHistory} from "./connection.js";
import {knownMessages, messageRowOf} from "./messages.js";
import {messageReference, replyIn} from "./lib/references.js";
import {openMenu} from "./menus.js";
import {widgetElements} from "./widgets.js";

const log = $("log"), home = $("feed");

// The log has a feed for the home page and a feed for each thread that the page has
// messages for or is showing (see threads.js). Each feed has three kinds of rows:
// messages from the game and chat from people (addMessage), the problems and replies of
// code you ran, with the code (startRun, addProblem, addReply, finishRun), and notes
// about the connection (addSystem). Every message is in a thread, so the home page's feed
// has only the last two kinds of rows.
const GROUP_SECONDS = 5 * 60;
// The feeds by thread (see threads.js), with "" for the home page. `shown` is the feed
// that's showing. Your code's problems and notes about the connection go in that feed.
const feeds = new Map([["", home]]);
let shown = home;
// The thread of each feed, or null for the home page's feed
const threadOf = new WeakMap([[home, null]]);
// The feed of a thread, or of the home page if `thread` is null. feedOf makes a thread's
// feed if the page doesn't have it.
function feedOf(thread) {
  let feed = feeds.get(thread || "");
  if (!feed) {
    feed = element("div", "feed hidden");
    $("log-body").append(feed);
    feeds.set(thread, feed);
    threadOf.set(feed, thread);
  }
  return feed;
}
// The state of each feed's older messages. The page asks the server for a feed's older
// messages a page at a time (see sendHistory), first when the feed shows. The format is
// {asked, loading, more, button}. `asked` is whether the page has asked for a page.
// `loading` is whether the page is waiting for a page. `more` is whether the thread has
// older messages than the feed has, and then `button` shows at the top of the feed. The
// button asks for the next page.
let histories = new WeakMap();
function historyOf(feed) {
  if (!histories.has(feed)) histories.set(feed, {asked: false, loading: false, more: false, button: null});
  return histories.get(feed);
}

// Ask for the page of a feed's messages before the oldest message that the feed has
function askOlder(feed) {
  const history = historyOf(feed), oldest = feed.querySelector(".row[data-id]");
  if (history.loading || !sendHistory(threadOf.get(feed), oldest ? Number(oldest.dataset.id) : undefined)) return;
  history.asked = history.loading = true;
  if (history.button) history.button.disabled = true;
}

// Show a page of a thread's older messages at the top of the thread's feed. The page
// format is {thread, messages, more} (see Game:thread_messages). The feed already has
// some of the messages, like the recent messages that the server sent on connecting. The
// page's other messages are older than the feed's.
function addHistory(page) {
  const feed = feedOf(page.thread || null), history = historyOf(feed);
  history.loading = false;
  history.more = !!page.more;
  const groups = [];
  let previous = null;
  for (const msg of Array.isArray(page.messages) ? page.messages : []) {
    if (!Number.isInteger(msg.id) || knownMessages.has(msg.id)) continue;
    knownMessages.set(msg.id, msg);
    const time = timeOf(msg), sender = senderOf(msg);
    const grouped = previous && previous.sender === sender && time - previous.time < GROUP_SECONDS;
    const row = messageRow(msg, grouped);
    if (grouped) groups[groups.length - 1].append(row);
    else groups.push(groupWith(row));
    previous = {sender, time, row};
  }
  if (history.button) history.button.remove();
  feed.prepend(...groups);
  // A feed that had no messages continues the page's last group
  if (previous && !lastGroups.has(feed)) lastGroups.set(feed, previous);
  if (history.more) {
    history.button ||= olderButton(feed);
    history.button.disabled = false;
    feed.prepend(history.button);
  }
}

function olderButton(feed) {
  const button = element("button", "older", "Show older messages");
  button.type = "button";
  button.addEventListener("click", () => askOlder(feed));
  return button;
}
// The last message's sender, time, and row in each feed. The next message from the same
// sender joins the last message's group if it comes soon after and nothing else came
// between. Each group of messages is in a .group element, so a theme can lay out a group
// as one post. The first row of a group has the sender's name and picture.
const lastGroups = new WeakMap();
const groupWith = (row) => {
  const group = element("div", "group");
  group.append(row);
  return group;
};
// The code that you're running and its problems. `run` is set from when the server shows
// the code as "input" until it says that the code is "done". The format is {code,
// problems, replies, done}. `done` is non-nil only for a run that another part of the
// page sent (see captureRun).
let run = null;
// The code that another part of the page sent, and the function that gets the code's
// result in place of the log, or null. The format is {code, done}.
let captured = null;

// Give the result of some code that the page is sending to `done`, in place of showing
// the result in the log. The result format is {problems, replies}. A problem with no code
// running, like a problem with parsing the code, is the code's result too. Call
// captureRun(null) to stop waiting for the result.
export function captureRun(code, done) {
  captured = code === null ? null : {code: code.trim(), done};
}

// Make a change to a feed, and limit the feed's length. changeLog forgets the messages in
// removed rows, so quotes of those messages say that they aren't in the log.
function changeLog(feed, change) {
  change();
  while (feed.children.length > 2000) {
    const first = feed.firstElementChild;
    for (const row of [first, ...first.querySelectorAll(".row")]) {
      if (row.dataset.id) knownMessages.delete(Number(row.dataset.id));
    }
    first.remove();
  }
}

// A time (in seconds), like "4:05 PM", with the date if it isn't today
export function timeElement(seconds) {
  const date = new Date(seconds * 1000), node = element("time");
  node.dateTime = date.toISOString();
  node.title = date.toLocaleString();
  node.textContent = date.toLocaleTimeString([], {hour: "numeric", minute: "2-digit"});
  if (date.toDateString() !== new Date().toDateString()) {
    node.textContent = date.toLocaleDateString([], {month: "short", day: "numeric"}) + ", " + node.textContent;
  }
  return node;
}

// A button for admins that puts the game back in its state before the entry with this seq
function revertButton(seq) {
  const button = element("button", "revert", "Revert");
  button.type = "button";
  button.title = "Put the game back as it was before this";
  button.addEventListener("click", () => {
    const reason = prompt("Put the game back as it was before this, for everyone? Why:");
    // The game state before this entry equals the state after the previous entry
    if (reason !== null) sendRevert(seq - 1, reason.trim() || undefined);
  });
  return button;
}

// A button that opens a message's menu (see menus.js). The button shows when the message's
// row is hovered.
function menuButton(id) {
  const button = element("button", "message-menu", "⋯");
  button.type = "button";
  button.title = "What you can do with this message";
  button.setAttribute("aria-haspopup", "dialog");
  button.addEventListener("click", () => openMenu(messageReference(id), button));
  return button;
}

// The reactions on a message or a post, as small buttons with an emoji and a count, or
// null for no reactions. `reactions` is a list of {emoji, count, mine}, and `reference`
// is the message's or the post's reference. A button with a count of 0 shows only the
// emoji. Clicking a button reacts with the emoji, or takes the reaction back if the
// person reacted with it (see rules/03-reactions.nom). Themes style the buttons.
export function reactionsElement(reactions, reference) {
  if (!Array.isArray(reactions) || !reactions.length) return null;
  const list = element("div", "reactions");
  for (const {emoji, count, mine} of reactions.filter((r) => r && typeof r.emoji === "string")) {
    const button = element("button", "reaction" + (mine ? " mine" : ""));
    button.type = "button";
    button.dataset.emoji = emoji;
    button.setAttribute("aria-pressed", String(!!mine));
    button.title = mine ? `Take back ${emoji}` : `React with ${emoji}`;
    button.append(element("span", "reaction-emoji", emoji));
    if (count > 0) button.append(element("span", "reaction-count", String(count)));
    button.addEventListener("click", () => send(`${mine ? "take back" : "react"} ${JSON.stringify(emoji)} ${mine ? "from" : "to"} ${reference}`));
    list.append(button);
  }
  return list;
}

// The sender of a message. All the messages in a group have the same sender.
function senderOf(msg) {
  return msg.from ? (msg.private ? "private " : "chat ") + msg.from : "game";
}

// The server's times are in milliseconds, and the log's are in seconds
function timeOf(msg) {
  return (msg.time || Date.now()) / 1000;
}

// A row for a message from the server. The message format is {text, from, private, time,
// id, seq, parts, censored}. People are their IDs. A message with `from` is chat that the
// person `from` said. Private chat is just for some people. A message without `from` is
// from the game. A game message with widgets
// (see widgets.js) shows them in place of its text. Only the game's messages show
// widgets, so nobody's chat has buttons that do something that it doesn't say. A message
// that starts with another message is a reply. A reply first shows a quote of the message
// that it replies to. A hidden message shows the reason for the hiding in place of its
// text. A row that's `grouped` with the previous row has no header, only the
// message's time.
function messageRow(msg, grouped) {
  const time = timeOf(msg);
  const row = element("div", "row " + (msg.from ? "chat" : "game"));
  row.classList.toggle("private", !!msg.private);
  row.classList.toggle("mentioned", mentionsMe(msg.text));
  if (msg.from) row.style.setProperty("--hue", hueOf(msg.from));
  const gutter = element("div", "gutter"), body = element("div", "body");
  if (grouped) {
    gutter.append(timeElement(time));
  } else {
    row.classList.add("first");
    if (msg.from) gutter.append(avatarNode(msg.from));
    else {
      const avatar = element("div", "avatar", "§");
      avatar.setAttribute("aria-hidden", "true");
      gutter.append(avatar);
    }
    const head = element("div", "head");
    head.append(msg.from ? nameNode(msg.from, "name") : element("span", "name", "Game"));
    if (msg.private) head.append(element("span", "tag", "private"));
    head.append(timeElement(time));
    body.append(head);
  }
  const text = element("div", "text");
  if (typeof msg.censored === "string") {
    text.classList.add("censored-message");
    text.append("Hidden: ", ...withReferences(msg.censored));
  } else if (!msg.from && Array.isArray(msg.parts)) {
    text.className = "widgets";
    text.append(...widgetElements(msg.parts));
  } else {
    const reply = replyIn(msg.text);
    if (reply) body.append(quoteNode(reply.id, messageReference(reply.id)));
    text.append(formatMessage(reply ? msg.text.slice(reply.length) : msg.text));
  }
  body.append(text);
  const reactions = msg.id !== undefined && reactionsElement(msg.reactions, messageReference(msg.id));
  if (reactions) body.append(reactions);
  row.append(gutter, body);
  if (msg.id !== undefined) row.append(menuButton(msg.id));
  if (amAdmin && msg.seq) row.append(revertButton(msg.seq));
  if (msg.seq) row.dataset.seq = msg.seq;
  if (msg.id !== undefined) row.dataset.id = msg.id;
  return row;
}

// Show a message from the server (see messageRow) in the feed of its thread. The message
// joins the previous message's group if both messages have the same sender, it comes soon
// after, and nothing else came between them.
function addMessage(msg) {
  if (msg.id !== undefined) knownMessages.set(msg.id, msg);
  const feed = feedOf(msg.thread);
  changeLog(feed, () => appendMessage(feed, msg));
}

function appendMessage(feed, msg) {
  const time = timeOf(msg), sender = senderOf(msg), last = lastGroups.get(feed);
  const grouped = last && last.sender === sender && time - last.time < GROUP_SECONDS
    && last.row.parentElement === feed.lastElementChild;
  const row = messageRow(msg, grouped);
  if (grouped) last.row.parentElement.append(row);
  else feed.append(groupWith(row));
  lastGroups.set(feed, {sender, time, row});
}

// Replace a row with a remade row. If the old row was the last group's row, the remade row
// takes the old row's place in the group.
function replaceRow(row, remade) {
  const last = lastGroups.get(row.closest(".feed"));
  row.replaceWith(remade);
  if (last && last.row === row) last.row = remade;
}

// Show a thread's feed (see threads.js), or the home page's
export function showFeed(thread) {
  shown = feedOf(thread);
  for (const feed of feeds.values()) feed.classList.toggle("hidden", feed !== shown);
  if (thread && !historyOf(shown).asked) askOlder(shown);
  scrollToEnd();
}

// Scroll to the bottom of the log (see #log in log.css)
export const scrollToEnd = () => log.scrollTop = 0;

// Update a message after it was hidden or shown again, or after its reactions changed.
// The update format is {id, text, parts, censored, reactions} (see Game:refresh_chat). If
// the message changed, markMessage remakes its row and quotes of it.
function markMessage(update) {
  const msg = knownMessages.get(update.id);
  if (!msg) return;
  const changed = {text: update.text, parts: update.parts, censored: update.censored,
    reactions: update.reactions};
  const before = {text: msg.text, parts: msg.parts, censored: msg.censored, reactions: msg.reactions};
  if (JSON.stringify(changed) === JSON.stringify(before)) return;
  Object.assign(msg, changed);
  const row = messageRowOf(update.id);
  changeLog(row ? row.closest(".feed") : shown, () => {
    if (row) replaceRow(row, messageRow(msg, !row.classList.contains("first")));
    for (const quote of document.querySelectorAll(`button.quote[data-id="${Number(update.id)}"]`)) {
      quote.replaceWith(quoteNode(update.id, messageReference(update.id)));
    }
  });
}

// Forget the log's messages, since they're from a game that the server doesn't have any
// more. The new game numbers its messages again, so forgetting keeps the old messages
// from being taken for the new game's messages. The old rows stay, but forgetMessages
// removes or disables the rows' buttons that would act on the old messages.
function forgetMessages() {
  knownMessages.clear();
  // The new game's threads have other messages, so the page asks for their pages again
  document.querySelectorAll(".feed > button.older").forEach((button) => button.remove());
  histories = new WeakMap();
  for (const row of document.querySelectorAll(".feed .row[data-id]")) {
    delete row.dataset.id;
    row.querySelectorAll("button.message-menu").forEach((button) => button.remove());
    row.querySelectorAll("button.quote").forEach((button) => button.disabled = true);
  }
  for (const quote of document.querySelectorAll("button.quote[data-id]")) {
    // Remove the quote's number, so that markMessage doesn't remake it for the new game's
    // message with that number
    quote.disabled = true;
    delete quote.dataset.id;
  }
}

// Code that you ran. The server shows the code back to you before it runs the code. The
// log shows the code only if it has a problem (see finishRun).
function startRun(msg) {
  finishRun();
  run = {code: msg.text, problems: [], replies: []};
  if (captured && captured.code === msg.text.trim()) {
    run.done = captured.done;
    captured = null;
  }
}

// The server is done running some code. The rules' replies and the code's problems show
// in rows that are just for you. The rows come after the game's messages from the run.
// If the code had no problem, each reply has its own row with the reply's title.
// Otherwise, one row has the code, the replies, the problems and a button that puts the
// code in the editor again.
function finishRun() {
  if (!run) return;
  const {code, problems, replies, done} = run;
  run = null;
  if (done) return done({problems, replies});
  if (!problems.length) {
    for (const reply of replies) justYouRow(reply.title, replyElement(reply));
    return;
  }
  const text = element("div", "text");
  text.append(formatMessage("```nomsu\n" + code + "\n```"));
  const edit = element("button", "edit-run", "Edit");
  edit.type = "button";
  edit.title = "Put this code in the editor";
  edit.addEventListener("click", () => emit("edit code", code));
  justYouRow("Your code", text, ...replies.map(replyElement), ...problems.map(problemElement), edit);
}

// A row that's just for you, with a name in its header
function justYouRow(name, ...contents) {
  changeLog(shown, () => {
    const row = element("div", "row private first run"), gutter = element("div", "gutter");
    const body = element("div", "body"), head = element("div", "head");
    row.style.setProperty("--hue", hueOf(myId));
    gutter.append(avatarNode(myId));
    head.append(element("span", "name", name), element("span", "tag", "just you"), timeElement(Date.now() / 1000));
    body.append(head, ...contents);
    row.append(gutter, body);
    shown.append(groupWith(row));
  });
}

// A reply's view. The reply format is {title, parts}.
function replyElement(reply) {
  const view = element("div", "widgets");
  view.append(...widgetElements(reply.parts));
  return view;
}

function problemElement(text) {
  const problem = element("div", "out error");
  problem.append(...withReferences(text));
  return problem;
}

// A problem with text that you sent. The problem waits to show with the code that you're
// running (see finishRun). If no code is running, like for a problem with table talk, the
// problem shows on its own.
function addProblem(text) {
  if (run) return run.problems.push(text);
  if (captured) {
    const {done} = captured;
    captured = null;
    return done({problems: [text], replies: []});
  }
  changeLog(shown, () => {
    const row = element("div", "row first"), body = element("div", "body");
    body.append(problemElement(text));
    row.append(element("div", "gutter"), body);
    shown.append(row);
  });
}

// A view that the rules sent back for code that you ran. The reply format is {title,
// parts}. The reply waits to show with the code (see finishRun). If no code is running,
// the reply shows in a row of its own.
function addReply(reply) {
  if (run) return run.replies.push(reply);
  justYouRow(reply.title, replyElement(reply));
}

// Remove the messages that you don't see any more, by their numbers, like the messages of
// the entries that a revert undid (see Game:refresh_chat). Quotes of the messages say that
// they aren't in the log.
function removeMessages(ids) {
  for (const id of ids) {
    const row = messageRowOf(id);
    knownMessages.delete(id);
    if (row) {
      const feed = row.closest(".feed"), last = lastGroups.get(feed), group = row.parentElement;
      const next = row.nextElementSibling;
      if (last && last.row === row) lastGroups.delete(feed);
      row.remove();
      if (group.classList.contains("group") && !group.children.length) group.remove();
      // The next message in the group starts the group now, with the sender's name
      const nextMsg = next && row.classList.contains("first") && knownMessages.get(Number(next.dataset.id));
      if (nextMsg) replaceRow(next, messageRow(nextMsg, false));
    }
    for (const quote of document.querySelectorAll(`button.quote[data-id="${Number(id)}"]`)) {
      quote.replaceWith(quoteNode(id, messageReference(id)));
    }
  }
}

export function addSystem(text) {
  finishRun();
  changeLog(shown, () => shown.append(element("div", "row system", text)));
}

// The id of the last message shown. On connecting, the server sends its recent messages
// again. The page only updates the messages that are already in the log.
let lastMessage = 0;

// Show a message from the server in the log
function receiveMessage(msg) {
  if (msg.id !== undefined) {
    // The server sends a known message again after a reconnect. Since the page showed the
    // message, the message might have been hidden or shown again. A revert lets a new
    // message take an old message's number, so a message with another event number or
    // time replaces the old message.
    const known = knownMessages.get(msg.id);
    if (known && known.seq === msg.seq && known.time === msg.time) return markMessage(msg);
    if (known) removeMessages([msg.id]);
    lastMessage = Math.max(lastMessage, msg.id);
  }
  if (msg.kind === "chat" || msg.kind === "announce") addMessage(msg);
  else if (msg.kind === "input") startRun(msg);
  else if (msg.kind === "error") addProblem(msg.text);
  else if (msg.kind === "view" && Array.isArray(msg.parts)) addReply(msg);
}

export function initLog() {
  on("welcome", (msg) => {
    // A shorter chat means that the server started a new game. The new game numbers its
    // messages again.
    if (msg.last_message < lastMessage) {
      lastMessage = 0;
      forgetMessages();
    }
  });
  on("message", receiveMessage);
  on("history", addHistory);
  on("removed", (msg) => {
    // The messages that you don't see any more, like the messages that a revert undid.
    // Their numbers can be used again, so the page takes the next message with one of
    // those numbers as new.
    removeMessages(msg.ids);
    lastMessage = Math.min(lastMessage, Math.min(...msg.ids) - 1);
  });
  on("marked", markMessage);
  on("done", finishRun);
}
