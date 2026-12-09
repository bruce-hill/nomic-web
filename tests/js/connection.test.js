// A replacement connection owns the online state, messages and heartbeat.
import {test} from "node:test";
import assert from "node:assert/strict";
import {connect, online, sendJSON} from "../../static/js/connection.js";
import {on} from "../../static/js/events.js";

test("only the current socket can deliver messages or close the connection", (t) => {
  const sockets = [], timers = new Map();
  let nextTimer = 0, messages = 0, closes = 0;
  class Socket {
    static OPEN = 1;
    readyState = 0;
    sent = [];
    constructor() { sockets.push(this); }
    close() { this.readyState = 3; }
    send(text) { this.sent.push(JSON.parse(text)); }
    receive(message) { this.onmessage({data: JSON.stringify(message)}); }
  }
  t.mock.method(globalThis, "setInterval", (fn) => {
    timers.set(++nextTimer, fn);
    return nextTimer;
  });
  t.mock.method(globalThis, "clearInterval", (timer) => timers.delete(timer));
  const globals = Object.getOwnPropertyDescriptors(globalThis);
  globalThis.WebSocket = Socket;
  globalThis.location = {protocol: "https:", host: "example.test"};
  t.after(() => {
    for (const key of ["WebSocket", "location"]) {
      if (globals[key]) Object.defineProperty(globalThis, key, globals[key]);
      else delete globalThis[key];
    }
  });
  on("panels", () => messages++);
  on("closed", () => closes++);

  connect("alice");
  const first = sockets[0];
  first.readyState = Socket.OPEN;
  first.receive({type: "welcome"});
  assert.equal(online, true);

  connect("bob");
  const second = sockets[1];
  assert.equal(first.readyState, 3);
  assert.equal(online, false);
  assert.equal(sendJSON({code: "hello"}), false);
  first.receive({type: "welcome"});
  first.receive({type: "panels"});
  assert.equal(online, false);
  assert.equal(messages, 0);

  second.readyState = Socket.OPEN;
  second.receive({type: "welcome"});
  first.onclose({});
  assert.equal(online, true);
  assert.equal(closes, 0);
  assert.equal(timers.size, 1);
  for (const heartbeat of timers.values()) heartbeat();
  assert.deepEqual(second.sent, [{ping: true}]);
  second.receive({type: "panels"});
  assert.equal(messages, 1);

  second.onclose({});
  assert.equal(online, false);
  assert.equal(closes, 1);
  assert.equal(timers.size, 0);
  assert.equal(sendJSON({code: "hello"}), false);
});
