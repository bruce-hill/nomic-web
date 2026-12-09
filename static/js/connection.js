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
  const previous = socket;
  socket = null;
  online = false;
  if (previous) previous.close();
  clearInterval(heartbeat);
  const proto = location.protocol === "https:" ? "wss:" : "ws:";
  const query = name ? `?name=${encodeURIComponent(name)}` : "";
  const current = new WebSocket(`${proto}//${location.host}/ws${query}`);
  socket = current;
  current.onmessage = (ev) => {
    if (socket !== current) return;
    const message = JSON.parse(ev.data);
    if (message.type === "welcome") online = true;
    emit(message.type, message);
  };
  current.onclose = (ev) => {
    if (socket !== current) return;
    socket = null;
    clearInterval(heartbeat);
    online = false;
    emit("closed", ev);
  };
  heartbeat = setInterval(() => sendJSON({ping: true}), HEARTBEAT_MS);
}

// Send a message to the server, and return whether it was sent. The server reads each
// message by its keys, like {dm_send, text} (see play in bin/server.lua).
export function sendJSON(message) {
  if (!socket || socket.readyState !== WebSocket.OPEN) return false;
  socket.send(JSON.stringify(message));
  return true;
}

// Send code to run. The server shows the code as "input" when it runs the code.
export const send = (text) => sendJSON({code: text});
