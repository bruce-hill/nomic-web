import {$, element, load, save} from "./dom.js";
import {on} from "./connection.js";
import {widgetElements} from "./widgets.js";
import {proposeEdit} from "./proposal.js";

// Panels that the rules define. The server sends panels as a list of {name, parts} or
// {name, error}. `parts` are the panel's widgets (see widgets.js), and it's empty when
// the panel is hidden. The page remembers the names of the panels that you've closed.
let closedPanels = new Set();
try { closedPanels = new Set(JSON.parse(load("nomic-closed-panels") || "[]")); } catch {}

// The code that defines each panel now, by name (see Game:panel_definitions), for its
// edit button. lastPanels is the last list of panels that the page showed, so that
// setPanelDefinitions can show them again when the definitions change.
let definitions = new Map(), lastPanels = null;
function setPanelDefinitions(list) {
  definitions = new Map(list || []);
  if (lastPanels) showPanels(lastPanels);
}

function showPanels(panels) {
  lastPanels = panels;
  const box = $("game");
  const shown = (panels || []).filter((p) => p && (p.error !== undefined || (Array.isArray(p.parts) && p.parts.length)));
  if (!shown.length) return box.replaceChildren(element("p", null, "The rules don't show anything here yet."));
  box.replaceChildren(...shown.map((panel) => {
    const name = String(panel.name), details = element("details", "panel"), body = element("div", "panel-body");
    // Themes place and style each panel by its name
    details.dataset.panel = name;
    details.open = !closedPanels.has(name);
    const summary = element("summary", null, name), code = definitions.get(name);
    if (code !== undefined) {
      const edit = element("button", "panel-edit", "Edit");
      edit.type = "button";
      edit.title = "Propose a change to this panel";
      edit.addEventListener("click", (e) => {
        // Keep the click from opening or closing the panel too
        e.preventDefault();
        proposeEdit(code);
      });
      summary.prepend(edit);
    }
    details.append(summary, body);
    details.addEventListener("toggle", () => {
      // Showing a new open panel fires this event too, and then nothing changes
      if (details.open !== closedPanels.has(name)) return;
      details.open ? closedPanels.delete(name) : closedPanels.add(name);
      save("nomic-closed-panels", JSON.stringify([...closedPanels]));
    });
    if (panel.error !== undefined) body.append(element("div", "problem", String(panel.error)));
    else body.append(...widgetElements(panel.parts));
    return details;
  }));
}

export function initPanels() {
  on("rules", (msg) => setPanelDefinitions(msg.panels));
  on("panels", (msg) => showPanels(msg.panels));
}
