import {element, escapeHTML, selectedByDrag} from "./dom.js";

// Your ID and username, once the server has welcomed you, and whether you can revert the game
export let myId = null, myName = null, amAdmin = false;
// The profile, like {username, name, image, pronouns, batches, location, github}, of everyone who has come to the game, by their ID
let profiles = {};
// Everyone's usernames, which show as @"name" tags, and Tab completes after "@", and their IDs
export let knownNames = new Map();

// A person in text is a reference (see format.js), like "𓊆person:guest:alice𓊇", and in
// code, it's (person with ID "guest:alice")
const PERSON_TEXT = /𓊆person:([^𓊇\n]+)𓊇/uy;
export const PERSON_CODE = /\(person with ID "([^"\\\n]+)"\)/y;

// Some text with each person in it, as text or code, written as they're shown, like
// @"alice", which is how they're typed
const PERSON = new RegExp(`${PERSON_TEXT.source}|${PERSON_CODE.source}`, "gu");
export const withNames = (text) => text.replace(PERSON, (_, inText, inCode) => `@"${nameOf(inText || inCode)}"`);

export function setMe(id, name, admin) { myId = id; myName = name; amAdmin = admin; }

// Everyone's profiles, by ID. People already on the page show their names as they are now.
export function setPeople(newProfiles) {
  profiles = newProfiles && !Array.isArray(newProfiles) ? newProfiles : {};
  knownNames = new Map(Object.keys(profiles).map((id) => [nameOf(id), id]));
  document.querySelectorAll(".person").forEach((el) => {
    el.dataset.name = el.querySelector(".who").dataset.name = nameOf(el.dataset.id);
    if (el.hasAttribute("aria-label")) el.setAttribute("aria-label", `@"${el.dataset.name}"`);
  });
  document.querySelectorAll(".person-name").forEach((el) => el.textContent = fullNameOf(el.dataset.id));
}

const nameOf = (id) => (profiles[id] && profiles[id].username) || id;
// The name that shows for a person, which is their full name if they have one
const fullNameOf = (id) => (profiles[id] && profiles[id].name) || nameOf(id);

// The page about a person, which people who logged in with the Recurse Center have
function profileUrl(id) {
  const m = /^rc:(\d+)$/.exec(id);
  return m && `https://www.recurse.com/directory/${m[1]}`;
}

// Something that shows a person's profile when clicked: a link to their page if they
// have one (so it can still be opened in a new tab), or a span
function profileTrigger(id) {
  const url = profileUrl(id);
  let node;
  if (url) {
    node = element("a");
    node.href = url;
    node.target = "_blank";
    node.rel = "noopener";
  } else {
    node = element("span");
    node.tabIndex = 0;
    node.setAttribute("role", "button");
    node.addEventListener("keydown", (e) => {
      if (e.key !== "Enter" && e.key !== " ") return;
      e.preventDefault();
      showProfile(id, node, true);
    });
  }
  node.setAttribute("aria-haspopup", "dialog");
  node.addEventListener("click", (e) => {
    if (e.ctrlKey || e.metaKey || e.shiftKey || e.button !== 0) return;
    e.preventDefault();
    if (selectedByDrag(e)) return;
    // A click with no mouse clicks in it came from the keyboard, like Enter on a link
    showProfile(id, node, e.detail === 0);
  });
  return node;
}

export const mentionsMe = (text) => !!myId && (text.includes(`𓊆person:${myId}𓊇`)
  || new RegExp(`(?:^|[^A-Za-z0-9_-])@"${myName}"`).test(text));

// A person's name, like @"alice", with its quotes marked so they can be shown fainter
export const mentionHTML = (name) => `@<span class="nt-quote">"</span>${escapeHTML(name)}<span class="nt-quote">"</span>`;

// A person, who shows as "@" and their name in quotes. `raw` is the text they're shown for,
// which is kept in the page (but not shown), so offsets into the text and copying it still
// work. (The name shows with CSS, on the .who in it, which is empty.)
const whoHTML = (id) => `<span class="who" data-name="${escapeHTML(nameOf(id))}"></span>`;
export function personHTML(id, raw) {
  return `<span class="nt-mention person${id === myId ? " me" : ""}" data-id="${escapeHTML(id)}"`
    + ` data-name="${escapeHTML(nameOf(id))}">${whoHTML(id)}<span class="raw" aria-hidden="true">${escapeHTML(raw)}</span></span>`;
}

// Like personHTML, but it shows their profile when clicked
export function personNode(id, raw) {
  const node = profileTrigger(id), span = element("span", "raw", raw);
  node.className = id === myId ? "nt-mention person me" : "nt-mention person";
  node.dataset.id = id;
  node.dataset.name = nameOf(id);
  // The name shows with CSS, which not everything reads
  node.setAttribute("aria-label", `@"${node.dataset.name}"`);
  span.setAttribute("aria-hidden", "true");
  node.innerHTML = whoHTML(id);
  node.append(span);
  return node;
}

// A name like @"alice" in text, which shows their profile when clicked
export function mentionNode(name) {
  const node = profileTrigger(knownNames.get(name));
  node.className = name === myName ? "nt-mention me" : "nt-mention";
  node.innerHTML = mentionHTML(name);
  return node;
}

// A person's name, which changes if they change it, and shows their profile
export function nameNode(id, className) {
  const node = profileTrigger(id);
  node.className = className + " person-name";
  node.dataset.id = id;
  node.textContent = fullNameOf(id);
  return node;
}

// A person's picture, or the first letter of their name if they don't have one, which
// shows their profile. It's always beside their name, which does the same, so it's left
// out for the keyboard and screen readers.
export function avatarNode(id) {
  const node = profileTrigger(id);
  node.className = "avatar";
  node.tabIndex = -1;
  node.setAttribute("aria-hidden", "true");
  fillAvatar(node, id);
  return node;
}

function fillAvatar(node, id) {
  const image = profiles[id] && profiles[id].image;
  if (typeof image === "string" && image.startsWith("https://")) {
    const img = element("img");
    img.src = image;
    img.alt = "";
    node.append(img);
  } else {
    node.textContent = [...fullNameOf(id)][0].toUpperCase();
  }
}

// The popup with a person's picture, name and what else their profile says, beside
// `anchor`, the name or picture that was clicked (see #profile in base.css). It's a popover,
// so clicking outside it or pressing Escape closes it. If it was opened from the keyboard
// (`focus`), focus goes to it, and the popover puts focus back when it closes.
let popup = null, popupAnchor = null;
export function showProfile(id, anchor, focus) {
  if (!popup) {
    popup = element("div");
    popup.id = "profile";
    popup.popover = "auto";
    popup.setAttribute("role", "dialog");
    popup.setAttribute("aria-labelledby", "profile-name");
    popup.tabIndex = -1;
    document.body.append(popup);
  }
  const profile = profiles[id] || {}, url = profileUrl(id);
  const picture = element("div", "avatar");
  fillAvatar(picture, id);
  const name = element("div", "profile-name", fullNameOf(id));
  name.id = "profile-name";
  const sub = element("div", "profile-sub", [`@"${nameOf(id)}"`, profile.pronouns].filter(Boolean).join(" · "));
  const facts = element("dl");
  const fact = (label, value) => {
    if (typeof value === "string" && value) facts.append(element("dt", null, label), element("dd", null, value));
  };
  fact(profile.batches && profile.batches.includes(";") ? "Batches" : "Batch", profile.batches);
  fact("Location", profile.location);
  if (!url) fact("Playing as", "a guest");
  const links = element("div", "profile-links");
  const link = (text, href) => {
    const a = element("a", null, text);
    a.href = href;
    a.target = "_blank";
    a.rel = "noopener";
    links.append(a);
  };
  if (url) link("Recurse profile ↗", url);
  if (typeof profile.github === "string" && /^[A-Za-z0-9-]+$/.test(profile.github)) {
    link("GitHub ↗", `https://github.com/${profile.github}`);
  }
  popup.style.setProperty("--hue", hueOf(id));
  popup.replaceChildren(picture, name, sub);
  if (facts.childElementCount) popup.append(facts);
  if (links.childElementCount) popup.append(links);
  if (popupAnchor) popupAnchor.style.anchorName = "";
  anchor.style.anchorName = "--profile-anchor";
  popupAnchor = anchor;
  popup.showPopover();
  if (focus) popup.focus({preventScroll: true});
}

// Each person's name and avatar have their own color
export function hueOf(id) {
  let hue = 0;
  for (const c of id) hue = (hue * 31 + c.codePointAt(0)) % 360;
  return hue;
}
