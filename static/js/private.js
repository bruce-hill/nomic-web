import {$, element} from "./dom.js";
import {fullNameOf, isKnown, PERSON} from "./people.js";

// Who some table talk is just for, if it starts with them and a colon, like
// '(Person "guest:alice"), (Person "guest:bob"): hi' or 'psst {(Person "guest:alice")}: hi'
// (which the editor shows as "@Alice Aardvark: hi"), as a list of the names that they're
// shown as, like "@Alice Aardvark", and the first one that isn't anyone, if one isn't, or
// null. This is how the server tells (see private_talk in lib/nomic.lua), so keep them the same.
// (made when it's first used, since this module is loaded while people.js still is)
let WHO = null;
function privateNames(text) {
  WHO = WHO || new RegExp(String.raw`^[\s,]*` + PERSON);
  text = text.trim();
  const braced = /^psst\s*\{/.exec(text);
  let rest = braced ? text.slice(braced[0].length) : text.replace(/^psst\s+/, "");
  const names = [];
  let unknown = null, m;
  while ((m = WHO.exec(rest))) {
    const shown = "@" + fullNameOf(m[1]);
    names.push(shown);
    if (!isKnown(m[1]) && !unknown) unknown = shown;
    rest = rest.slice(m[0].length);
  }
  if (!names.length || !(braced ? /^[\s,]*\}\s*:/ : /^\s*:/).test(rest)) return null;
  return {names, unknown};
}

// Show who what's typed is just for, while it's private table talk, or that it won't be
// sent if one of them isn't anyone
let shown = null;
export function showPrivateHint(text) {
  const found = privateNames(text), names = found && found.names, unknown = found && found.unknown;
  const hint = names ? (unknown ? `unknown ${unknown}` : `private ${names.join(" ")}`) : null;
  if (hint === shown) return;
  shown = hint;
  const box = $("private-hint");
  box.classList.toggle("hidden", !names);
  box.classList.toggle("problem", !!unknown);
  $("editor").classList.toggle("private", !!names && !unknown);
  if (!names) return box.replaceChildren();
  if (unknown) return box.replaceChildren(`${unknown} isn't anyone here, so this won't be sent.`);
  const people = names.flatMap((name, i) => [i ? ", " : "", element("span", "nt-mention", name)]);
  box.replaceChildren("Just for ", ...people, " and you");
}
