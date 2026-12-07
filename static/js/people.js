import {$, element} from "./dom.js";
import {on} from "./events.js";
import {escapeHTML} from "./lib/html.js";
import {personReference} from "./lib/references.js";

// Your ID once the server has welcomed you, and whether you can revert the game
export let myId = null, amAdmin = false;
// The profiles of everyone who has come to the game, by ID. The profile format is
// {username, name, image, pronouns, batches, location, github}.
let profiles = {};

function setMe(id, admin) { myId = id; amAdmin = admin; }

// Set everyone's profiles, by ID. Names already on the page change to the people's current
// names.
function setPeople(newProfiles) {
  profiles = newProfiles && !Array.isArray(newProfiles) ? newProfiles : {};
  document.querySelectorAll(".person-pill").forEach((el) => {
    el.querySelector(".who").dataset.name = fullNameOf(el.dataset.id);
    el.setAttribute("aria-label", "@" + fullNameOf(el.dataset.id));
  });
  document.querySelectorAll(".person-name").forEach((el) => el.textContent = fullNameOf(el.dataset.id));
}

export const nameOf = (id) => (profiles[id] && profiles[id].username) || id;
// The name that shows for a person. The name is the person's full name if they have one,
// and otherwise their username.
export const fullNameOf = (id) => (profiles[id] && profiles[id].name) || nameOf(id);
// The IDs of everyone who has come to the game. Typing "@" completes these people (see
// completion.js).
export const everyone = () => Object.keys(profiles);
// A person's profile, or {} if the page doesn't have it
export const profileOf = (id) => profiles[id] || {};

// The URL of a person's page, or null. Only people who logged in with the Recurse Center have
// a page.
export function profileUrl(id) {
  const m = /^rc:(\d+)$/.exec(id);
  return m && `https://www.recurse.com/directory/${m[1]}`;
}

// An element that shows a person's profile when clicked or hovered over (see profile.js).
// The element is a link to the person's page if they have one, so that it can still open
// in a new tab. Otherwise, the element is a span.
function profileTrigger(id) {
  const url = profileUrl(id);
  let node;
  if (url) {
    node = element("a", null, {href: url, target: "_blank", rel: "noopener"});
  } else {
    node = element("span", null, {tabIndex: 0, role: "button"});
  }
  node.setAttribute("aria-haspopup", "dialog");
  node.dataset.profile = id;
  return node;
}

export const mentionsMe = (text) => !!myId && text.includes(personReference(myId));

// A person as HTML. A person is a reference, like (Person "guest:alice") (see
// lib/references.js). The person shows as a pill with "@" and their name, like "@Alice
// Aardvark", in code and in text alike. `raw` is the reference. The pill keeps `raw` in
// the page but hidden, so that offsets into the text and copying still work. CSS shows
// the name on the pill's empty .who span.
export function personHTML(id, raw) {
  return `<span class="nt-mention person-pill${id === myId ? " me" : ""}" data-id="${escapeHTML(id)}"`
    + ` aria-label="@${escapeHTML(fullNameOf(id))}"><span class="who" data-name="${escapeHTML(fullNameOf(id))}"></span>`
    + `<span class="raw" aria-hidden="true">${escapeHTML(raw)}</span></span>`;
}

// Like personHTML, but as a node that shows the person's profile when clicked
export function personNode(id, raw) {
  const node = profileTrigger(id);
  node.className = id === myId ? "nt-mention person-pill me" : "nt-mention person-pill";
  node.dataset.id = id;
  // CSS shows the name, and not every tool reads CSS
  node.setAttribute("aria-label", "@" + fullNameOf(id));
  node.append(element("span", "who", {dataset: {name: fullNameOf(id)}}),
    element("span", "raw", raw, {"aria-hidden": "true"}));
  return node;
}

// A person's name. The name updates when the person changes it, and clicking it shows
// their profile.
export function nameNode(id, className) {
  const node = profileTrigger(id);
  node.className = className + " person-name";
  node.dataset.id = id;
  node.textContent = fullNameOf(id);
  return node;
}

// A person's picture, or the first letter of their name if they have no picture. The
// avatar shows the person's profile. The avatar is always beside the person's name, and
// the name also shows the profile, so the keyboard and screen readers skip the avatar.
export function avatarNode(id) {
  const node = profileTrigger(id);
  node.className = "avatar";
  node.tabIndex = -1;
  node.setAttribute("aria-hidden", "true");
  fillAvatar(node, id);
  return node;
}

// Put a person's picture in an avatar, or the first letter of their name
export function fillAvatar(node, id) {
  const image = profiles[id] && profiles[id].image;
  if (typeof image === "string" && image.startsWith("https://")) {
    node.append(element("img", null, {src: image, alt: ""}));
  } else {
    node.textContent = [...fullNameOf(id)][0].toUpperCase();
  }
}

// The hue of a person's name and avatar. Each person has a color of their own.
export function hueOf(id) {
  let hue = 0;
  for (const c of id) hue = (hue * 31 + c.codePointAt(0)) % 360;
  return hue;
}

// The IDs of the people who are online
let online = new Set();
export const isOnline = (id) => online.has(id);

// Who's online, by ID. The presence widgets show it too (see widgets.js). The header
// lists the other people who are online by name. The header already shows the viewer.
function showUsers(users) {
  online = new Set(users);
  document.querySelectorAll(".presence[data-person]").forEach((dot) => {
    dot.classList.toggle("online", online.has(dot.dataset.person));
  });
  const others = users.filter((id) => id !== myId).sort((a, b) => nameOf(a).localeCompare(nameOf(b)));
  $("users").replaceChildren(others.length ? "Online: " : "");
  others.forEach((id, i) => {
    if (i) $("users").append(", ");
    $("users").append(element("b", null, [nameNode(id, "")]));
  });
}

export function initPeople() {
  on("welcome", (msg) => setMe(msg.id, !!msg.admin));
  on("users", (msg) => {
    setPeople(msg.profiles);
    showUsers(msg.users);
  });
  on("closed", () => $("users").textContent = "");
}
