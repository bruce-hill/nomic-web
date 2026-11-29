import {element, escapeHTML, selectedByDrag, actAsButton, hidden, newTabLink} from "./dom.js";
import {fillMenu, popup, onHover, isShownBeside} from "./menus.js";
import {messagesAddress} from "./messages.js";

// Your ID once the server has welcomed you, and whether you can revert the game
export let myId = null, amAdmin = false;
// The profiles of everyone who has come to the game, by ID. The profile format is
// {username, name, image, pronouns, batches, location, github}.
let profiles = {};

// A person in text or code is a reference (see refs.js), like (Person "guest:alice").
// PERSON matches the reference and captures the person's ID. The ID has to fit in quotes
// (see references.lua).
export const PERSON = String.raw`\(Person "([^"\n$]+)"\)`;
export const PERSON_CODE = new RegExp(PERSON, "y");
export const personReference = (id) => `(Person "${id}")`;

export function setMe(id, admin) { myId = id; amAdmin = admin; }

// Set everyone's profiles, by ID. Names already on the page change to the people's current
// names.
export function setPeople(newProfiles) {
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
// Whether someone with some ID has come to the game
export const isKnown = (id) => Object.hasOwn(profiles, id);
// The IDs of everyone who has come to the game. Typing "@" completes these people (see
// completion.js).
export const everyone = () => Object.keys(profiles);

// The URL of a person's page, or null. Only people who logged in with the Recurse Center have
// a page.
function profileUrl(id) {
  const m = /^rc:(\d+)$/.exec(id);
  return m && `https://www.recurse.com/directory/${m[1]}`;
}

// An element that shows a person's profile when clicked or hovered over. The element is a
// link to the person's page if they have one, so that it can still open in a new tab.
// Otherwise, the element is a span.
function profileTrigger(id) {
  const url = profileUrl(id), node = url ? newTabLink(url) : element("span");
  if (!url) actAsButton(node, () => showProfile(id, node, true));
  node.setAttribute("aria-haspopup", "dialog");
  node.addEventListener("click", (e) => {
    if (e.ctrlKey || e.metaKey || e.shiftKey || e.button !== 0) return;
    e.preventDefault();
    if (selectedByDrag(e)) return;
    // A click event with a detail of 0 came from the keyboard, like Enter on a link
    showProfile(id, node, e.detail === 0);
  });
  onHover(node, () => showProfile(id, node, false, true));
  return node;
}

export const mentionsMe = (text) => !!myId && text.includes(personReference(myId));

// A person as HTML. A person is a reference, like (Person "guest:alice") (see refs.js).
// The person shows as a pill with "@" and their name, like "@Alice Aardvark", in code and
// in text alike. `raw` is the reference. The pill keeps `raw` in the page but hidden, so
// that offsets into the text and copying still work. CSS shows the name on the pill's
// empty .who span.
export function personHTML(id, raw) {
  return `<span class="nt-mention person-pill${id === myId ? " me" : ""}" data-id="${escapeHTML(id)}"`
    + ` aria-label="@${escapeHTML(fullNameOf(id))}"><span class="who" data-name="${escapeHTML(fullNameOf(id))}"></span>`
    + `<span class="raw" aria-hidden="true">${escapeHTML(raw)}</span></span>`;
}

// Like personHTML, but as a node that shows the person's profile when clicked
export function personNode(id, raw) {
  const node = profileTrigger(id), who = element("span", "who");
  node.className = id === myId ? "nt-mention person-pill me" : "nt-mention person-pill";
  node.dataset.id = id;
  who.dataset.name = fullNameOf(id);
  // CSS shows the name, and not every tool reads CSS
  node.setAttribute("aria-label", "@" + fullNameOf(id));
  node.append(who, hidden(element("span", "raw", raw)));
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
  return fillAvatar(hidden(node), id);
}

// Show a person's picture or the first letter of their name in `node`, and return `node`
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
  return node;
}

// The popup with a person's picture, name, other profile facts, and menu, beside
// `anchor`. The rules define the menu (see menus.js). `anchor` is the clicked or hovered
// name or picture (see popup in menus.js). The menu's buttons close the popup. If the
// keyboard opened the popup (`focus`), focus goes to it, and the popover puts focus back
// when it closes. The menu's buttons settle when hovering opens the popup (`hover`).
let profilePopup = null;
export function showProfile(id, anchor, focus, hover = false) {
  if (!profilePopup) {
    profilePopup = popup("profile", "--profile-anchor", ".profile-menu .buttons button, .profile-message");
    profilePopup.node.setAttribute("aria-labelledby", "profile-name");
  }
  const node = profilePopup.node;
  if (!isShownBeside(anchor)) {
    const profile = profiles[id] || {}, url = profileUrl(id);
    const name = element("div", "profile-name", fullNameOf(id));
    name.id = "profile-name";
    const sub = element("div", "profile-sub", ["@" + nameOf(id), profile.pronouns].filter(Boolean).join(" · "));
    const facts = element("dl");
    const fact = (label, value) => {
      if (typeof value === "string" && value) facts.append(element("dt", null, label), element("dd", null, value));
    };
    fact(profile.batches && profile.batches.includes(";") ? "Batches" : "Batch", profile.batches);
    fact("Location", profile.location);
    if (!url) fact("Playing as", "a guest");
    const links = element("div", "profile-links");
    if (url) links.append(newTabLink(url, "Recurse profile ↗"));
    if (typeof profile.github === "string" && /^[A-Za-z0-9-]+$/.test(profile.github)) {
      links.append(newTabLink(`https://github.com/${profile.github}`, "GitHub ↗"));
    }
    node.style.setProperty("--hue", hueOf(id));
    node.replaceChildren(fillAvatar(element("div", "avatar"), id), name, sub);
    if (facts.childElementCount) node.append(facts);
    if (links.childElementCount) node.append(links);
    const menu = element("div", "profile-menu");
    node.append(menu);
    fillMenu(menu, personReference(id), undefined, hover);
  }
  const profile = profiles[id] || {}, url = profileUrl(id);
  const picture = element("div", "avatar");
  fillAvatar(picture, id);
  const name = element("div", "profile-name", fullNameOf(id));
  name.id = "profile-name";
  const sub = element("div", "profile-sub", ["@" + nameOf(id), profile.pronouns].filter(Boolean).join(" · "));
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
  node.style.setProperty("--hue", hueOf(id));
  node.replaceChildren(picture, name, sub);
  if (facts.childElementCount) node.append(facts);
  if (links.childElementCount) node.append(links);
  // A link to the direct messages with the person. The rules decide whether the person may
  // be messaged when a message is sent (see rules/25-direct-messages.nom).
  if (id !== myId) {
    const message = element("a", "profile-message", "Message");
    message.href = messagesAddress(id);
    node.append(message);
  }
  const menu = element("div", "profile-menu");
  node.append(menu);
  fillMenu(menu, personReference(id), undefined, hover);
  profilePopup.show(anchor, hover);
  if (focus) node.focus({preventScroll: true});
}

// The hue of a person's name and avatar. Each person has a color of their own.
export function hueOf(id) {
  let hue = 0;
  for (const c of id) hue = (hue * 31 + c.codePointAt(0)) % 360;
  return hue;
}
