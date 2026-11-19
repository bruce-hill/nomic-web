import {$, element} from "./dom.js";
import {knownNames, mentionHTML} from "./people.js";

// The usernames that some table talk is just for, if it starts with them and a colon, like
// '@"alice", @"bob": hi' or 'psst {@"alice", @"bob"}: hi', or null. This is how the server tells
// (see private_talk in lib/nomic.lua), so keep them the same.
function privateNames(text) {
  text = text.trim();
  let who = (/^psst\s*\{([^}]*)\}\s*:/.exec(text) || [])[1];
  if (who === undefined) who = (/^(@"[^:\n]*):/.exec(text.replace(/^psst\s+/, "")) || [])[1];
  if (who === undefined) return null;
  const names = [...who.matchAll(/@"([A-Za-z0-9_ -]+)"/g)].map((m) => m[1]);
  if (!names.length || !/^[\s,]*$/.test(who.replace(/@"[A-Za-z0-9_ -]+"/g, ""))) return null;
  return names;
}

// Show who what's typed is just for, while it's private table talk, or that it won't be
// sent if one of them isn't anyone
let shown = null;
export function showPrivateHint(text) {
  const names = privateNames(text), unknown = names && names.find((name) => !knownNames.has(name));
  const hint = names ? (unknown ? `unknown ${unknown}` : `private ${names.join(" ")}`) : null;
  if (hint === shown) return;
  shown = hint;
  const box = $("private-hint");
  box.classList.toggle("hidden", !names);
  box.classList.toggle("problem", !!unknown);
  $("editor").classList.toggle("private", !!names && !unknown);
  if (!names) return box.replaceChildren();
  if (unknown) return box.replaceChildren(`@"${unknown}" isn't anyone here, so this won't be sent.`);
  const people = names.flatMap((name, i) => {
    const node = element("span", "nt-mention");
    node.innerHTML = mentionHTML(name);
    return [i ? ", " : "", node];
  });
  box.replaceChildren("Just for ", ...people, " and you");
}
