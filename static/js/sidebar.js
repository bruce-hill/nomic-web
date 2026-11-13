import {$, load, save} from "./dom.js";
import {highlightNomsu} from "./nomsu.js";

// Which tab of the sidebar is showing: "panels", "reference" (the actions and rules) or "guide"
export let tab = "guide";
export function showTab(name) {
  tab = name;
  $("guide").classList.toggle("hidden", name !== "guide");
  $("panels").classList.toggle("hidden", name !== "panels");
  $("reference").classList.toggle("hidden", name !== "reference");
  document.querySelectorAll("#tabs button").forEach((b) => b.classList.toggle("chosen", b.dataset.tab === name));
  save("nomic-tab", name);
}

export function initSidebar() {
  document.querySelectorAll("#tabs button").forEach((b) => b.addEventListener("click", () => showTab(b.dataset.tab)));
  const saved = load("nomic-tab");
  if (saved === "reference" || saved === "panels") showTab(saved);
  document.querySelectorAll("#guide pre.nomsu").forEach((pre) => pre.innerHTML = highlightNomsu(pre.textContent));

  if (window.innerWidth <= 900) $("rules").classList.add("hidden");
  $("toggle-rules").addEventListener("click", () => $("rules").classList.toggle("hidden"));
}
