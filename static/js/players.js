// Your name, once the server has welcomed you
export let myName = null;
// Everyone who has joined the game, whose names show as @name tags, and Tab completes after "@"
export let knownPlayers = new Set();

export function setMyName(name) { myName = name; }
export function setKnownPlayers(names) { knownPlayers = new Set(names); }

export const mentionsMe = (text) => !!myName && new RegExp(`(?:^|[^A-Za-z0-9_-])@${myName}(?![A-Za-z0-9_-])`).test(text);

// Each player's name and avatar have their own color
export function hueOf(name) {
  let hue = 0;
  for (const c of name) hue = (hue * 31 + c.codePointAt(0)) % 360;
  return hue;
}
