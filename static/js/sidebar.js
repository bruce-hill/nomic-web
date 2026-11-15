import {$, load, save} from "./dom.js";

// Which tab of the sidebar is showing: "game" (the panels) or "rules" (the actions and rules)
export let tab = "game";
const tabs = () => [...document.querySelectorAll("#tabs [role=tab]")];
export function showTab(name) {
  tab = name;
  // Only the chosen tab is in the Tab order, and the arrow keys go between them
  for (const b of tabs()) {
    const chosen = b.dataset.tab === name;
    $(b.dataset.tab).classList.toggle("hidden", !chosen);
    b.setAttribute("aria-selected", chosen);
    b.tabIndex = chosen ? 0 : -1;
  }
  save("nomic-tab", name);
  showView();
}

// On a narrow screen, the header's buttons for the log ("chat") and each of the sidebar's tabs
function showView() {
  const view = $("sidebar").classList.contains("hidden") ? "chat" : tab;
  for (const b of document.querySelectorAll("#views button")) b.setAttribute("aria-pressed", b.dataset.view === view);
}

const narrow = () => window.innerWidth <= 900;

export function showSidebar(shown) {
  $("sidebar").classList.toggle("hidden", !shown);
  $("toggle-sidebar").setAttribute("aria-expanded", shown);
  showView();
  // On a narrow screen it covers the log, so whether it's showing there isn't remembered
  if (!narrow()) save("nomic-sidebar", shown ? "shown" : "hidden");
}

// The sidebar's width: what was chosen, and what it is after leaving the log some room
const DEFAULT_WIDTH = 440, MIN_WIDTH = 280, MIN_LOG = 320;
let chosen = Number(load("nomic-sidebar-width")) || DEFAULT_WIDTH, width;
function fitWidth() {
  const max = Math.max(MIN_WIDTH, $("panes").clientWidth - MIN_LOG);
  width = Math.round(Math.min(max, Math.max(MIN_WIDTH, chosen)));
  $("panes").style.setProperty("--sidebar-width", `${width}px`);
  const resizer = $("sidebar-resizer");
  resizer.setAttribute("aria-valuenow", width);
  resizer.setAttribute("aria-valuemax", max);
}
function resize(to) {
  chosen = to;
  fitWidth();
  save("nomic-sidebar-width", chosen = width);
}

function initResizer() {
  const resizer = $("sidebar-resizer");
  resizer.addEventListener("pointerdown", (e) => {
    if (e.button !== 0) return;
    e.preventDefault();
    resizer.setPointerCapture(e.pointerId);
    resizer.classList.add("dragging");
    document.body.classList.add("resizing");
    const right = $("panes").getBoundingClientRect().right;
    const move = (e) => resize(right - e.clientX);
    resizer.addEventListener("pointermove", move);
    resizer.addEventListener("lostpointercapture", () => {
      resizer.classList.remove("dragging");
      document.body.classList.remove("resizing");
      resizer.removeEventListener("pointermove", move);
    }, {once: true});
  });
  resizer.addEventListener("dblclick", () => resize(DEFAULT_WIDTH));
  resizer.addEventListener("keydown", (e) => {
    const step = e.shiftKey ? 80 : 20;
    const to = {ArrowLeft: width + step, ArrowRight: width - step, Home: Infinity, End: MIN_WIDTH}[e.key];
    if (to === undefined) return;
    e.preventDefault();
    resize(to);
  });
  fitWidth();
  window.addEventListener("resize", fitWidth);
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
  if (saved === "rules") showTab(saved);

  if (narrow() || load("nomic-sidebar") === "hidden") showSidebar(false);
  initResizer();
  for (const b of document.querySelectorAll("#views button")) {
    b.addEventListener("click", () => {
      if (b.dataset.view !== "chat") showTab(b.dataset.view);
      showSidebar(b.dataset.view !== "chat");
    });
  }
  $("toggle-sidebar").addEventListener("click", () => showSidebar($("sidebar").classList.contains("hidden")));
  showView();
}
