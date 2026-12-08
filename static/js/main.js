// Joining the game. Each part of the page handles the server's messages about that part
// (see on in connection.js).
import {$, load, save} from "./dom.js";
import {initPeople} from "./people.js";
import {initProfiles} from "./profile.js";
import {connect} from "./connection.js";
import {on} from "./events.js";
import {initEditors} from "./editor.js";
import {addSystem, initLog} from "./log.js";
import {initPages} from "./pages.js";
import {initMenus} from "./menus.js";
import {initRules} from "./rules.js";
import {initPanels} from "./panels.js";
import {initFeeds} from "./feeds.js";
import {initSidebar} from "./sidebar.js";
import {initActions} from "./actions.js";
import {loadEmoji} from "./emoji.js";
import {initInput} from "./input.js";
import {initProposalEditor} from "./proposal.js";
import {initSettings} from "./settings.js";
import {initWidgets} from "./widgets.js";
import {initViewport} from "./viewport.js";

// Whether the server lets people play as guests. The server says so when it turns someone
// away.
let guests = false;
// How the last connection went: whether the server welcomed the person, turned them away,
// or closed the connection because they connected again somewhere else
let welcomed = false, rejected = false, replaced = false;
// The page reconnects by itself after it loses a connection that the server welcomed.
// `joinedAs` is the name of the last join. `retryMs` is the wait before the next try, and
// it doubles after each failed try, up to MAX_RETRY_MS. `retryMs` is 0 while the page
// isn't reconnecting.
let joinedAs = null, retryMs = 0, retryTimer = null, waitTimer = null;
const FIRST_RETRY_MS = 1000, MAX_RETRY_MS = 30 * 1000;
// After the server's code changes, the server replays the whole history before it answers
// anyone. The connection stays open and silent until then, so the page explains the wait.
const STARTING_MS = 3000;
const STARTING_TEXT = "The server is starting up. Starting up can take a few minutes after "
    + "an update. The page will connect when the server is ready.";

function setStatus(online, text) {
  $("status").className = online ? "online" : "offline";
  $("status").textContent = text;
}

// Connect as the person in the session cookie, or as a guest named `name`
function join(name) {
  clearTimeout(retryTimer);
  clearTimeout(waitTimer);
  joinedAs = name;
  welcomed = rejected = replaced = false;
  connect(name);
  waitTimer = setTimeout(() => {
    if (!welcomed && !rejected) $("login-err").textContent = STARTING_TEXT;
  }, STARTING_MS);
}

// Try to connect again after a wait
function retry() {
  retryMs = retryMs ? Math.min(2 * retryMs, MAX_RETRY_MS) : FIRST_RETRY_MS;
  setStatus(false, "reconnecting");
  retryTimer = setTimeout(() => join(joinedAs), retryMs);
}

// The handlers of the messages about joining. The other parts of the page add their
// handlers first, so the handlers of "welcome" run after the parts of the page know who
// the person is.
function initJoining() {
  on("welcome", (msg) => {
    welcomed = true;
    clearTimeout(waitTimer);
    if (retryMs) addSystem("Reconnected.");
    retryMs = 0;
    save("nomic-name", msg.name);
    $("login").close();
    setStatus(true, msg.name);
  });
  on("rejected", (msg) => {
    // The person isn't logged in, or there was a problem. A rejection for not being
    // logged in has no text.
    rejected = true;
    clearTimeout(waitTimer);
    guests = msg.guests;
    // When the server offers neither logins nor guests, nobody can join it. The server
    // refuses to start that way, so say so instead of leaving the dialog empty.
    $("login-err").textContent = msg.text || (!msg.login && !guests
        ? "The server isn't set up for anyone to join." : "");
    $("rc-login").classList.toggle("hidden", !msg.login);
    $("name").classList.toggle("hidden", !guests);
    $("connect").classList.toggle("hidden", !guests && !msg.text);
    if (guests) $("name").focus();
  });
  // The person connected again somewhere else, like in another tab, and this connection
  // is closing
  on("replaced", () => replaced = true);
  on("closed", () => {
    clearTimeout(waitTimer);
    setStatus(false, "offline");
    // A connection in another tab replaced this one, so a reconnection here would replace
    // that one in turn
    if (!replaced && !rejected && (welcomed || retryMs)) {
      if (welcomed) addSystem("Disconnected from the server. Reconnecting…");
      retry();
      return;
    }
    retryMs = 0;
    if (replaced) {
      addSystem("You connected somewhere else, like in another tab, so this one was disconnected.");
      $("login-err").textContent = "Connected somewhere else. Reconnect here?";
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
initPages();
initFeeds();
initWidgets();
initMenus();
initProfiles();
initRules();
initPanels();
initInput();
initProposalEditor();
initSettings();
initViewport();
initJoining();
loadEmoji();

$("login").querySelector("form").addEventListener("submit", (e) => {
  e.preventDefault();
  $("login-err").textContent = "";
  join(guests ? $("name").value.trim() : null);
});
// When the network comes back, a reconnection doesn't wait for its timer
window.addEventListener("online", () => {
  if (retryMs) join(joinedAs);
});
$("name").value = load("nomic-name") || "";
$("login").showModal();
join(null);
