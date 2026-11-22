import {$, element} from "./dom.js";
import {fullNameOf, isKnown, PERSON} from "./people.js";

// The people that some table talk is just for, if the talk starts with people and a colon.
// Examples are '(Person "guest:alice"), (Person "guest:bob"): hi' and
// 'psst {(Person "guest:alice")}: hi'. The editor shows the second example as
// "@Alice Aardvark: hi". The result format is {names, unknown}, or null for talk that isn't
// private. `names` lists the names that the people are shown as, like "@Alice Aardvark".
// `unknown` is the first name that doesn't belong to anyone, or null. The server finds
// private talk the same way (see private_talk in lib/nomic.lua), so keep the two the same.
// privateNames makes WHO on first use, since this module loads while people.js is still
// loading.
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

// While the typed text is private table talk, show the people that the text is just for. If
// one of the names doesn't belong to anyone, show that the text won't be sent instead.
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
