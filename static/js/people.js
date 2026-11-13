// Your ID and username, once the server has welcomed you
export let myId = null, myName = null;
// The profile, like {username}, of everyone who has come to the game, by their ID
let profiles = {};
// Everyone's usernames, which show as @name tags, and Tab completes after "@"
export let knownNames = new Set();

// A person in text is their ID in a cartouche, like "𓊆guest:alice𓊇", and in code, it's
// (person with ID "guest:alice")
export const PERSON_TEXT = /𓊆([^𓊇\n]+)𓊇/uy;
export const PERSON_CODE = /\(person with ID "([^"\\\n]+)"\)/y;

export function setMe(id, name) { myId = id; myName = name; }

// Everyone's profiles, by ID. People already on the page show their names as they are now.
export function setPeople(newProfiles) {
  profiles = newProfiles && !Array.isArray(newProfiles) ? newProfiles : {};
  knownNames = new Set(Object.keys(profiles).map(nameOf));
  document.querySelectorAll(".person").forEach((el) => el.dataset.name = nameOf(el.dataset.id));
  document.querySelectorAll(".person-name").forEach((el) => el.textContent = nameOf(el.dataset.id));
}

export const nameOf = (id) => (profiles[id] && profiles[id].username) || id;

export const mentionsMe = (text) => !!myId && (text.includes(`𓊆${myId}𓊇`)
  || new RegExp(`(?:^|[^A-Za-z0-9_-])@${myName}(?![A-Za-z0-9_-])`).test(text));

const escape = (text) => text.replace(/[&<>"]/g, (c) => ({"&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;"})[c]);

// A person, who shows as "@" and their name. `raw` is the text they're shown for, which
// is kept in the page (but not shown), so offsets into the text and copying it still work.
export function personHTML(id, raw) {
  return `<span class="nt-mention person${id === myId ? " me" : ""}" data-id="${escape(id)}"`
    + ` data-name="${escape(nameOf(id))}"><span class="raw">${escape(raw)}</span></span>`;
}

export function personNode(id, raw) {
  const span = document.createElement("span");
  span.innerHTML = personHTML(id, raw);
  return span.firstChild;
}

// A person's name, which changes if they change it
export function nameNode(id, className) {
  const span = document.createElement("span");
  span.className = className + " person-name";
  span.dataset.id = id;
  span.textContent = nameOf(id);
  return span;
}

// Each person's name and avatar have their own color
export function hueOf(id) {
  let hue = 0;
  for (const c of id) hue = (hue * 31 + c.codePointAt(0)) % 360;
  return hue;
}
