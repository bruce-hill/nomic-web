import {element, selectedByDrag} from "./dom.js";
import {personReference} from "./lib/references.js";
import {fillMenu, popup, onHover, isShownBeside} from "./menus.js";
import {threadAddress} from "./messages.js";
import {myId, nameOf, fullNameOf, hueOf, profileOf, profileUrl, fillAvatar} from "./people.js";

// The popup with a person's picture, name, other profile facts, and menu, beside
// `anchor`. The rules define the menu (see menus.js). `anchor` is the clicked or hovered
// name or picture (see popup in menus.js). The menu's buttons close the popup. If the
// keyboard opened the popup (`focus`), focus goes to it, and the popover puts focus back
// when it closes. The menu's buttons settle when hovering opens the popup (`hover`).
let profilePopup = null;
function showProfile(id, anchor, focus, hover = false) {
  if (!profilePopup) {
    profilePopup = popup("profile", "--profile-anchor", ".profile-menu .buttons button, .profile-message");
    profilePopup.node.setAttribute("aria-labelledby", "profile-name");
  }
  const node = profilePopup.node;
  if (isShownBeside(anchor)) {
    profilePopup.show(anchor, hover);
    if (focus) node.focus({preventScroll: true});
    return;
  }
  node.style.setProperty("--hue", hueOf(id));
  node.replaceChildren(...profileElements(id));
  node.querySelector(".profile-name").id = "profile-name";
  const menu = element("div", "profile-menu");
  node.append(menu);
  fillMenu(menu, personReference(id), undefined, hover);
  // A link to the person's page, which has the direct messages with the person (see
  // rules/27-direct-messages.nom). The menu already has a box to send a message.
  if (id !== myId) {
    node.append(element("a", "profile-message", "Open conversation", {href: threadAddress(personReference(id))}));
  }
  profilePopup.show(anchor, hover);
  if (focus) node.focus({preventScroll: true});
}

// A person's picture, name, other profile facts, and links. The profile popup and the
// person's page show them (see threads.js). The element that holds them sets --hue to the
// person's hue.
export function profileElements(id) {
  const profile = profileOf(id), url = profileUrl(id);
  const picture = element("div", "avatar");
  fillAvatar(picture, id);
  const name = element("div", "profile-name", fullNameOf(id));
  const sub = element("div", "profile-sub", ["@" + nameOf(id), profile.pronouns].filter(Boolean).join(" · "));
  const facts = element("dl");
  const fact = (label, value) => {
    if (typeof value === "string" && value) facts.append(element("dt", null, label), element("dd", null, value));
  };
  fact(profile.batches && profile.batches.includes(";") ? "Batches" : "Batch", profile.batches);
  fact("Location", profile.location);
  if (!url) fact("Playing as", "a guest");
  const links = element("div", "profile-links");
  const link = (text, href) => links.append(element("a", null, text, {href, target: "_blank", rel: "noopener"}));
  if (url) link("Recurse profile ↗", url);
  if (typeof profile.github === "string" && /^[A-Za-z0-9-]+$/.test(profile.github)) {
    link("GitHub ↗", `https://github.com/${profile.github}`);
  }
  const titles = element("div", "profile-titles");
  titles.append(name, sub);
  const heading = element("div", "profile-heading");
  heading.append(picture, titles);
  const nodes = [heading];
  if (facts.childElementCount) nodes.push(facts);
  if (links.childElementCount) nodes.push(links);
  return nodes;
}

export function initProfiles() {
  // A person's name or picture (see profileTrigger in people.js) shows the person's profile
  // when it's clicked or hovered over. A name that isn't a link also shows the profile when
  // Enter or Space is pressed on it.
  const trigger = (e) => e.target.closest("[data-profile]");
  document.addEventListener("click", (e) => {
    const node = trigger(e);
    if (!node || e.ctrlKey || e.metaKey || e.shiftKey || e.button !== 0) return;
    e.preventDefault();
    if (selectedByDrag(e)) return;
    // A click event with a detail of 0 came from the keyboard, like Enter on a link
    showProfile(node.dataset.profile, node, e.detail === 0);
  });
  document.addEventListener("keydown", (e) => {
    const node = (e.key === "Enter" || e.key === " ") && trigger(e);
    if (!node || node.tagName === "A") return;
    e.preventDefault();
    showProfile(node.dataset.profile, node, true);
  });
  onHover("[data-profile]", (node) => showProfile(node.dataset.profile, node, false, true));
}
