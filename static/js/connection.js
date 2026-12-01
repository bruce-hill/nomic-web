import {emit} from "./events.js";

// The WebSocket to the server. The server sends JSON messages that have a `type`, and the
// page sends it code to run. Each message from the server is an event named by its type,
// and the event named "closed" comes when the connection closes (see events.js).
let socket = null, heartbeat = null;
// Whether the server welcomed the person on the open connection. Other parts of the page
// enable their buttons for sending code by this value and by the events "welcome" and
// "closed".
export let online = false;
// How often the page tells the server that it's still open. The server drops connections
// that send nothing for 90 seconds (see play in bin/server.lua). Browsers can slow timers in
// background tabs down to once a minute, and that's still often enough.
const HEARTBEAT_MS = 25 * 1000;

// Connect as the person in the session cookie, or as a guest named `name`. Close the
// previous connection first, if there is one.
export function connect(name) {
  if (socket) socket.onclose = null, socket.close();
  clearInterval(heartbeat);
  const proto = location.protocol === "https:" ? "wss:" : "ws:";
  const query = name ? `?name=${encodeURIComponent(name)}` : "";
  socket = new WebSocket(`${proto}//${location.host}/ws${query}`);
  socket.onmessage = (ev) => {
    const message = JSON.parse(ev.data);
    if (message.type === "welcome") online = true;
    emit(message.type, message);
  };
  socket.onclose = (ev) => { clearInterval(heartbeat); online = false; emit("closed", ev); };
  heartbeat = setInterval(() => sendJSON({ping: true}), HEARTBEAT_MS);
}

// Send a message to the server, and return whether it was sent. The server reads each
// message by its keys, like {dm_send, text} (see play in bin/server.lua).
export function sendJSON(message) {
  if (!socket || socket.readyState !== WebSocket.OPEN) return false;
  socket.send(JSON.stringify(message));
  return true;
}

// Send code or table talk to run, from a thread (see threads.js) or from the home page.
// The server shows code as "input" when it runs the code. The server announces table talk
// instead of showing it as input.
export const send = (text, thread) => sendJSON({code: text, thread: thread || undefined});
