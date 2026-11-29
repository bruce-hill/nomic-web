// Joining the game, and showing the server's messages
import {$, element, load, save} from "./dom.js";
import {setMe, setPeople, nameNode} from "./people.js";
import {connect} from "./connection.js";
import {renderEditors, updateHints} from "./editor.js";
import {setClickables} from "./refs.js";
import {addMessage, startRun, addProblem, addReply, addSystem, finishRun, removeMessages, markMessage, forgetMessages,
  addHistory} from "./log.js";
import {initThreads, threadsConnected, setThreads, threadMessage} from "./threads.js";
import {knownMessages} from "./messages.js";
import {showMenu} from "./menus.js";
import {showRules, initRules} from "./rules.js";
import {showPanels, setPanelDefinitions} from "./panels.js";
import {setFeeds, showFeeds, markFeedMessage} from "./feeds.js";
import {setNotifications, initNotifications} from "./notifications.js";
import {initDirectMessages, setConversations, addDirectMessage, addDirectHistory, showDirectProblem, refreshMessages,
  showDirectReported} from "./direct_messages.js";
import {initSidebar} from "./sidebar.js";
import {setActions} from "./actions.js";
import {loadEmoji} from "./emoji.js";
import {initInput, chat} from "./input.js";
import {initProposalEditor, setDraftURL, stopWaitingForServer} from "./proposal.js";
import {initSettings} from "./settings.js";

// Whether the server lets people play as guests. The server says so when it turns someone
// away.
let guests = false;

// The id of the last message shown. On connecting, the server sends its recent messages
// again. The page only updates the messages that are already in the log.
let lastMessage = 0;

function setStatus(online, text) {
  $("status").className = online ? "online" : "offline";
  $("status").textContent = text;
  $("send").disabled = !online;
  $("dm-send").disabled = !online;
  document.querySelectorAll("#game button:not(.unavailable), .feed .widgets button:not(.unavailable), #thread-menu button:not(.unavailable)")
    .forEach((b) => b.disabled = !online);
}

// What the page does with each type of message from the server, other than the messages
// about joining (see join)
const HANDLERS = {
  // Who's online, by ID, and everyone's profiles
  users: (msg) => {
    setPeople(msg.profiles);
    renderEditors();
    $("users").replaceChildren("Online: ",
      ...msg.users.flatMap((id, i) => [i ? ", " : "", element("b", null, nameNode(id, ""))]));
  },
  rules: (msg) => {
    showRules(msg.rules || [], msg.enactments || [], msg.links || [], msg.events || [], msg.commands || []);
    setPanelDefinitions(msg.panels);
  },
  panels: (msg) => showPanels(msg.panels),
  actions: (msg) => {
    setClickables(msg.clickables);
    setActions(msg.actions, msg.rule_actions || []);
    updateHints();
  },
  message: (msg) => {
    if (msg.id !== undefined) {
      // The server sends a known message again after a reconnect. Since the page showed
      // the message, the message might have been hidden or shown again. A revert lets a
      // new message take an old message's number, so a message with another event number
      // or time replaces the old message.
      const known = knownMessages.get(msg.id);
      if (known && known.seq === msg.seq && known.time === msg.time) return markMessage(msg);
      if (known) removeMessages([msg.id]);
      lastMessage = Math.max(lastMessage, msg.id);
    }
    if (msg.kind === "chat" || msg.kind === "announce") {
      addMessage(msg);
      threadMessage(msg);
    } else if (msg.kind === "input") startRun(msg);
    else if (msg.kind === "error") addProblem(msg.text);
    else if (msg.kind === "view" && Array.isArray(msg.parts)) addReply(msg);
  },
  history: addHistory,
  threads: (msg) => setThreads(msg.threads, msg.general, msg.titles),
  // The messages that you don't see any more, like the messages that a revert undid.
  // Their numbers can be used again, so the page takes the next message with one of those
  // numbers as new.
  removed: (msg) => {
    removeMessages(msg.ids);
    lastMessage = Math.min(lastMessage, Math.min(...msg.ids) - 1);
  },
  marked: markMessage,
  menu: showMenu,
  done: () => finishRun(),
};

// Connect as the person in the session cookie, or as a guest named `name`
function join(name) {
  let welcomed = false, rejected = false, replaced = false;
  connect(name, (msg) => {
    if (msg.type === "welcome") {
      welcomed = true;
      setMe(msg.id, !!msg.admin);
      setDraftURL(msg.draft_url, msg.id);
      // A shorter chat means that the server started a new game. The new game numbers its
      // messages again.
      if (msg.last_message < lastMessage) {
        lastMessage = 0;
        forgetMessages();
      }
      save("nomic-name", msg.name);
      $("login").close();
      setStatus(true, msg.name);
      addSystem(`Connected as ${msg.name}. See "How to play" in the side panel for how this works.`);
      threadsConnected();
      chat.area.focus();
    } else if (msg.type === "rejected") {
      // The person isn't logged in, or there was a problem. A rejection for not being logged
      // in has no text.
      rejected = true;
      guests = msg.guests;
      $("login-err").textContent = msg.text;
      $("rc-login").classList.toggle("hidden", !msg.login);
      $("name").classList.toggle("hidden", !guests);
      $("connect").classList.toggle("hidden", !guests && !msg.text);
      if (guests) $("name").focus();
    } else if (msg.type === "replaced") {
      // The person connected again somewhere else, like in another tab, and this connection
      // is closing
      replaced = true;
    } else if (msg.type === "users") {
      setPeople(msg.profiles);
      renderEditors();
      showUsers(msg.users);
      refreshMessages();
    } else if (msg.type === "rules") {
      showRules(msg.rules || [], msg.enactments || [], msg.links || [], msg.events || [], msg.commands || []);
      setPanelDefinitions(msg.panels);
    } else if (msg.type === "panels") {
      showPanels(msg.panels);
    } else if (msg.type === "notifications") {
      setNotifications(msg.notifications, msg.unread);
    } else if (msg.type === "dm_list") {
      setConversations(msg.list, msg.blocked);
    } else if (msg.type === "dm") {
      addDirectMessage(msg.with, msg.message);
    } else if (msg.type === "dm_history") {
      addDirectHistory(msg);
    } else if (msg.type === "dm_problem") {
      showDirectProblem(msg.with, msg.text);
    } else if (msg.type === "dm_reported") {
      showDirectReported(msg.with, msg.problem);
    } else if (msg.type === "feeds") {
      setFeeds(msg.feeds, msg.openings);
    } else if (msg.type === "actions") {
      setClickables(msg.clickables);
      setActions(msg.actions, msg.rule_actions || []);
      updateHints();
    } else if (msg.type === "message") {
      if (msg.id !== undefined) {
        // The server sends a known message again after a reconnect. Since the page showed
        // the message, the message might have been hidden or shown again. A revert lets a
        // new message take an old message's number, so a message with another event
        // number or time replaces the old message.
        const known = knownMessages.get(msg.id);
        if (known && known.seq === msg.seq && known.time === msg.time) return markMessage(msg);
        if (known) removeMessages([msg.id]);
        lastMessage = Math.max(lastMessage, msg.id);
      }
      if (msg.kind === "chat" || msg.kind === "announce") addMessage(msg);
      else if (msg.kind === "input") startRun(msg);
      else if (msg.kind === "error") addProblem(msg.text);
      else if (msg.kind === "view" && Array.isArray(msg.parts)) addReply(msg);
      if (msg.kind === "chat" || msg.kind === "announce") {
        threadMessage(msg);
        showFeeds();
      }
    } else if (msg.type === "history") {
      addHistory(msg);
    } else if (msg.type === "threads") {
      setThreads(msg.threads, msg.titles);
      showFeeds();
    } else if (msg.type === "removed") {
      // The messages that you don't see any more, like the messages that a revert undid.
      // Their numbers can be used again, so the page takes the next message with one of
      // those numbers as new.
      removeMessages(msg.ids);
      lastMessage = Math.min(lastMessage, Math.min(...msg.ids) - 1);
    } else if (msg.type === "marked") {
      markMessage(msg);
      markFeedMessage(msg);
    } else if (msg.type === "menu") {
      showMenu(msg);
    } else if (msg.type === "done") {
      finishRun();
    }
  }, () => {
    setStatus(false, "offline");
    stopWaitingForServer();
    $("users").textContent = "";
    if (replaced) {
      addSystem("You connected somewhere else, like in another tab, so this one was disconnected.");
      $("login-err").textContent = "Connected somewhere else. Reconnect here?";
    } else if (welcomed) {
      addSystem("Disconnected from server.");
      $("login-err").textContent = "Disconnected. Reconnect?";
    } else if (!rejected) {
      $("login-err").textContent = "Couldn't connect to the server.";
    }
    if (!rejected) $("connect").classList.remove("hidden");
    if (!$("login").open) $("login").showModal();
  });
}

initSidebar();
initThreads();
initRules();
initInput();
initProposalEditor();
initSettings();
initNotifications();
initDirectMessages();
loadEmoji();

$("login").querySelector("form").addEventListener("submit", (e) => {
  e.preventDefault();
  $("login-err").textContent = "";
  join(guests ? $("name").value.trim() : null);
});
$("name").value = load("nomic-name") || "";
$("login").showModal();
join(null);
