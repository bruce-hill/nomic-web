// Pick the page's theme before the page first shows, so that the page doesn't flash the
// default theme first. A module runs too late for that, so this script isn't a module. A
// theme is a stylesheet in static/themes/. The theme link in index.html lists the themes,
// and the first theme is the default. People pick a theme in the settings (see
// settings.js), and a "theme" parameter in the page's address, like ?theme=forum, picks
// one too.
(() => {
  const link = document.getElementById("theme"), themes = link.dataset.themes.split(" ");
  let theme = new URLSearchParams(location.search).get("theme");
  try {
    if (themes.includes(theme)) localStorage.setItem("nomic-theme", theme);
    else theme = localStorage.getItem("nomic-theme");
  } catch {}
  if (themes.includes(theme)) link.href = `themes/${theme}.css`;
})();
