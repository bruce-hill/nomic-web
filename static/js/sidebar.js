import {$, load, save} from "./dom.js";
import {emit} from "./events.js";

// Which page is showing: "chat" (the log, with the sidebar's panels beside it), "rules" or
// "messages" (see direct_messages.js)
export let page = "chat";
export function showPage(name) {
  page = name;
  $("panes").classList.toggle("hidden", name !== "chat");
  $("rules").classList.toggle("hidden", name !== "rules");
  $("messages").classList.toggle("hidden", name !== "messages");
  save("nomic-page", name);
  showView();
}

// The header's buttons for the pages. On a narrow screen, the sidebar covers the log, so the
// header also has a button for the log ("chat") and a button for the sidebar ("game").
function showView() {
  const view = page === "chat" && narrow() && !$("sidebar").classList.contains("hidden") ? "game" : page;
  for (const b of document.querySelectorAll("#views button")) b.setAttribute("aria-pressed", b.dataset.view === view);
}

const narrow = () => window.innerWidth <= 900;

export function showSidebar(shown) {
  $("sidebar").classList.toggle("hidden", !shown);
  $("toggle-sidebar").setAttribute("aria-expanded", shown);
  showView();
  // On a narrow screen, the sidebar covers the log, so the page doesn't remember whether
  // it shows there
  if (!narrow()) save("nomic-sidebar", shown ? "shown" : "hidden");
}

// The sidebar's width. `chosen` is the chosen width, and `width` is the width after leaving
// the log some room.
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
  window.addEventListener("resize", () => { fitWidth(); showView(); });
}

export function initSidebar() {
  if (load("nomic-page") === "rules") showPage("rules");
  if (narrow() || load("nomic-sidebar") === "hidden") showSidebar(false);
  initResizer();
  for (const b of document.querySelectorAll("#views button")) {
    b.addEventListener("click", () => {
      const view = b.dataset.view;
      emit("view chosen", view);
      showPage(view === "rules" ? "rules" : "chat");
      if (view === "game") showSidebar(true);
      else if (view === "chat" && narrow()) showSidebar(false);
    });
  }
  $("toggle-sidebar").addEventListener("click", () => showSidebar($("sidebar").classList.contains("hidden")));
  showView();
}
