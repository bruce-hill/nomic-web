import {$, load, save} from "./dom.js";

// The page's look comes from one theme, a stylesheet in static/themes/ that loads after
// the core stylesheets. THEMES lists the themes by name, and the first is the default. A
// "theme" parameter in the page's address, like ?theme=dark, picks a theme, and the page
// remembers the choice.
const THEMES = ["dark"];

export function applyTheme() {
  const asked = new URLSearchParams(location.search).get("theme");
  if (THEMES.includes(asked)) save("nomic-theme", asked);
  const saved = load("nomic-theme");
  const theme = THEMES.includes(saved) ? saved : THEMES[0];
  const link = $("theme");
  if (link.getAttribute("href") !== `themes/${theme}.css`) link.href = `themes/${theme}.css`;
}
