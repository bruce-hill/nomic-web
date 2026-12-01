import {$, element, save} from "./dom.js";

// The settings dialog. Each setting applies at once, and the page remembers it in
// localStorage.

// The theme setting picks a stylesheet in static/themes/ (see theme.js). The theme link
// in index.html lists the themes, and the setting shows each theme's name capitalized.
function initThemeSetting() {
  const link = $("theme"), choice = $("setting-theme");
  for (const name of link.dataset.themes.split(" ")) {
    const option = element("option", null, name[0].toUpperCase() + name.slice(1), {value: name});
    choice.append(option);
  }
  choice.value = link.getAttribute("href").match(/^themes\/(.*)\.css$/)[1];
  choice.addEventListener("change", () => {
    link.href = `themes/${choice.value}.css`;
    save("nomic-theme", choice.value);
  });
}

// The mode setting is "system", "light" or "dark". theme.js applies the mode and defines
// applyMode and currentMode.
function initModeSetting() {
  const choice = $("setting-mode");
  choice.value = window.currentMode();
  choice.addEventListener("change", () => {
    window.applyMode(choice.value);
    save("nomic-mode", choice.value);
  });
}

export function initSettings() {
  $("open-settings").addEventListener("click", () => $("settings").showModal());
  initThemeSetting();
  initModeSetting();
}
