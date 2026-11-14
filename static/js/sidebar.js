import {$, load, save} from "./dom.js";
import {highlightNomsu} from "./nomsu.js";

// Which tab of the sidebar is showing: "panels", "reference" (the actions and rules) or "guide"
export let tab = "guide";
const tabs = () => [...document.querySelectorAll("#tabs [role=tab]")];
export function showTab(name) {
  tab = name;
  $("guide").classList.toggle("hidden", name !== "guide");
  $("panels").classList.toggle("hidden", name !== "panels");
  $("reference").classList.toggle("hidden", name !== "reference");
  // Only the chosen tab is in the Tab order, and the arrow keys go between them
  for (const b of tabs()) {
    b.setAttribute("aria-selected", b.dataset.tab === name);
    b.tabIndex = b.dataset.tab === name ? 0 : -1;
  }
  save("nomic-tab", name);
}

export function showSidebar(shown) {
  $("rules").classList.toggle("hidden", !shown);
  $("toggle-rules").setAttribute("aria-expanded", shown);
}

export function initSidebar() {
  tabs().forEach((b) => b.addEventListener("click", () => showTab(b.dataset.tab)));
  $("tabs").addEventListener("keydown", (e) => {
    const all = tabs(), i = all.indexOf(document.activeElement);
    const to = {ArrowLeft: i - 1, ArrowRight: i + 1, Home: 0, End: all.length - 1}[e.key];
    if (i < 0 || to === undefined) return;
    e.preventDefault();
    const next = all[(to + all.length) % all.length];
    showTab(next.dataset.tab);
    next.focus();
  });
  const saved = load("nomic-tab");
  if (saved === "reference" || saved === "panels") showTab(saved);
  document.querySelectorAll("#guide pre.nomsu").forEach((pre) => pre.innerHTML = highlightNomsu(pre.textContent));

  if (window.innerWidth <= 900) showSidebar(false);
  $("toggle-rules").addEventListener("click", () => showSidebar($("rules").classList.contains("hidden")));
}
