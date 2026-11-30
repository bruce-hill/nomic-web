// Joining the game. Each part of the page handles the server's messages about that part
// (see on in connection.js).
import {$, load, save} from "./dom.js";
import {initPeople} from "./people.js";
import {initProfiles} from "./profile.js";
import {connect} from "./connection.js";
import {on} from "./events.js";
import {initEditors} from "./editor.js";
import {addSystem, initLog} from "./log.js";
import {initThreads} from "./threads.js";
import {initMenus} from "./menus.js";
import {initRules} from "./rules.js";
import {initPanels} from "./panels.js";
import {initFeeds} from "./feeds.js";
import {initNotifications} from "./notifications.js";
import {initDirectMessages} from "./direct_messages.js";
import {initSidebar} from "./sidebar.js";
import {initActions} from "./actions.js";
import {loadEmoji} from "./emoji.js";
import {initInput, chat} from "./input.js";
import {initProposalEditor} from "./proposal.js";
import {initSettings} from "./settings.js";

// Whether the server lets people play as guests. The server says so when it turns someone
// away.
let guests = false;
// How the last connection went: whether the server welcomed the person, turned them away,
// or closed the connection because they connected again somewhere else
let welcomed = false, rejected = false, replaced = false;

function setStatus(online, text) {
  $("status").className = online ? "online" : "offline";
  $("status").textContent = text;
  $("send").disabled = !online;
  $("dm-send").disabled = !online;
  document.querySelectorAll("#game button:not(.unavailable), .feed .widgets button:not(.unavailable), #thread-menu button:not(.unavailable)")
    .forEach((b) => b.disabled = !online);
}

// Connect as the person in the session cookie, or as a guest named `name`
function join(name) {
  welcomed = rejected = replaced = false;
  connect(name);
}

// The handlers of the messages about joining. The other parts of the page add their
// handlers first, so the handlers of "welcome" run after the parts of the page know who
// the person is.
function initJoining() {
  on("welcome", (msg) => {
    welcomed = true;
    save("nomic-name", msg.name);
    $("login").close();
    setStatus(true, msg.name);
    addSystem(`Connected as ${msg.name}. See "How to play" in the side panel for how this works.`);
    chat.area.focus();
  });
  on("rejected", (msg) => {
    // The person isn't logged in, or there was a problem. A rejection for not being
    // logged in has no text.
    rejected = true;
    guests = msg.guests;
    $("login-err").textContent = msg.text;
    $("rc-login").classList.toggle("hidden", !msg.login);
    $("name").classList.toggle("hidden", !guests);
    $("connect").classList.toggle("hidden", !guests && !msg.text);
    if (guests) $("name").focus();
  });
  // The person connected again somewhere else, like in another tab, and this connection
  // is closing
  on("replaced", () => replaced = true);
  on("closed", () => {
    setStatus(false, "offline");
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

// The order matters where several parts of the page handle one type of message. For
// example, the people's names change before the editors show the names again.
initPeople();
initActions();
initEditors();
initLog();
initSidebar();
initThreads();
initFeeds();
initMenus();
initProfiles();
initRules();
initPanels();
initInput();
initProposalEditor();
initSettings();
initNotifications();
initDirectMessages();
initJoining();
loadEmoji();

$("login").querySelector("form").addEventListener("submit", (e) => {
  e.preventDefault();
  $("login-err").textContent = "";
  join(guests ? $("name").value.trim() : null);
});
$("name").value = load("nomic-name") || "";
$("login").showModal();
join(null);
