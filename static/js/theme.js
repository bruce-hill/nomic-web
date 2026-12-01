// Pick the page's theme and mode before the page first shows, so that the page doesn't
// flash the default theme first. A module runs too late for that, so this script isn't a
// module. A theme is a stylesheet in static/themes/. The theme link in index.html lists
// the themes, and the first theme is the default. People pick a theme in the settings
// (see settings.js), and a "theme" parameter in the page's address, like ?theme=forum,
// picks one too.
//
// The mode is "light", "dark" or "system". The root element's data-mode attribute is
// "light" or "dark", and each theme colors the page for both values. The "system" mode
// follows the system's color scheme. People pick a mode in the settings, and a "mode"
// parameter in the page's address picks one too. settings.js calls applyMode when the
// mode changes.
(() => {
  const params = new URLSearchParams(location.search);
  const link = document.getElementById("theme"), themes = link.dataset.themes.split(" ");
  let theme = params.get("theme");
  try {
    if (themes.includes(theme)) localStorage.setItem("nomic-theme", theme);
    else theme = localStorage.getItem("nomic-theme");
  } catch {}
  if (themes.includes(theme)) link.href = `themes/${theme}.css`;

  const modes = ["system", "light", "dark"], systemDark = matchMedia("(prefers-color-scheme: dark)");
  let mode = params.get("mode");
  try {
    if (modes.includes(mode)) localStorage.setItem("nomic-mode", mode);
    else mode = localStorage.getItem("nomic-mode");
  } catch {}
  const applyMode = (choice) => {
    mode = modes.includes(choice) ? choice : "system";
    const dark = mode === "dark" || (mode === "system" && systemDark.matches);
    document.documentElement.dataset.mode = dark ? "dark" : "light";
  };
  window.applyMode = applyMode;
  window.currentMode = () => mode;
  systemDark.addEventListener("change", () => applyMode(mode));
  applyMode(mode);
})();
