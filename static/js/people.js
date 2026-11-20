import {element, escapeHTML, selectedByDrag} from "./dom.js";
import {fillMenu, closeMenusIn} from "./menus.js";

// Your ID and username, once the server has welcomed you, and whether you can revert the game
export let myId = null, myName = null, amAdmin = false;
// The profile, like {username, name, image, pronouns, batches, location, github}, of everyone who has come to the game, by their ID
let profiles = {};

// A person in text or code is a reference (see refs.js), like (Person "guest:alice"),
// which this matches, with their ID (which has to fit in quotes: see references.lua)
export const PERSON = String.raw`\(Person "([^"\n$]+)"\)`;
export const PERSON_CODE = new RegExp(PERSON, "y");
export const personReference = (id) => `(Person "${id}")`;

export function setMe(id, name, admin) { myId = id; myName = name; amAdmin = admin; }

// Everyone's profiles, by ID. People already on the page show their names as they are now.
export function setPeople(newProfiles) {
  profiles = newProfiles && !Array.isArray(newProfiles) ? newProfiles : {};
  document.querySelectorAll(".person-pill").forEach((el) => {
    el.querySelector(".who").dataset.name = fullNameOf(el.dataset.id);
    el.setAttribute("aria-label", "@" + fullNameOf(el.dataset.id));
  });
  document.querySelectorAll(".person-name").forEach((el) => el.textContent = fullNameOf(el.dataset.id));
}

export const nameOf = (id) => (profiles[id] && profiles[id].username) || id;
// The name that shows for a person, which is their full name if they have one
export const fullNameOf = (id) => (profiles[id] && profiles[id].name) || nameOf(id);
// Whether someone with some ID has come to the game
export const isKnown = (id) => Object.hasOwn(profiles, id);
// The IDs of everyone who has come to the game, which "@" completes (see completion.js)
export const everyone = () => Object.keys(profiles);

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

export const mentionsMe = (text) => !!myId && text.includes(`(Person "${myId}")`);

// A person (a reference, like (Person "guest:alice"): see refs.js), who shows as a pill
// with "@" and their name, like "@Alice Aardvark", in code and in text alike. `raw` is the
// reference, which is kept in the page (but not shown), so offsets into the text and
// copying it still work. (The name shows with CSS, on the .who in it, which is empty.)
export function personHTML(id, raw) {
  return `<span class="nt-mention person-pill${id === myId ? " me" : ""}" data-id="${escapeHTML(id)}"`
    + ` aria-label="@${escapeHTML(fullNameOf(id))}"><span class="who" data-name="${escapeHTML(fullNameOf(id))}"></span>`
    + `<span class="raw" aria-hidden="true">${escapeHTML(raw)}</span></span>`;
}

// Like personHTML, but it shows their profile when clicked
export function personNode(id, raw) {
  const node = profileTrigger(id), span = element("span", "raw", raw), who = element("span", "who");
  node.className = id === myId ? "nt-mention person-pill me" : "nt-mention person-pill";
  node.dataset.id = id;
  who.dataset.name = fullNameOf(id);
  // The name shows with CSS, which not everything reads
  node.setAttribute("aria-label", "@" + fullNameOf(id));
  span.setAttribute("aria-hidden", "true");
  node.append(who, span);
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

// The popup with a person's picture, name and what else their profile says, and their
// menu, which the rules define (see menus.js), beside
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
    // Like a menu's, its menu's buttons close it (see openMenu)
    popup.addEventListener("click", (e) => {
      if (e.target.closest(".profile-menu .buttons button")) popup.hidePopover();
    });
    // (Toggle events come later, when it might have been opened again)
    popup.addEventListener("toggle", () => { if (!popup.matches(":popover-open")) closeMenusIn(popup); });
    document.body.append(popup);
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
  popup.style.setProperty("--hue", hueOf(id));
  popup.replaceChildren(picture, name, sub);
  if (facts.childElementCount) popup.append(facts);
  if (links.childElementCount) popup.append(links);
  const menu = element("div", "profile-menu");
  popup.append(menu);
  fillMenu(menu, personReference(id));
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
