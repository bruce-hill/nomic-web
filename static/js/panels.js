import {$, element, load, save} from "./dom.js";
import {on} from "./events.js";
import {patchChildren, patchWidgets} from "./widgets.js";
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
  // Each panel keeps its element while its name and its edit button stay, and its body
  // keeps the widgets that didn't change (see showPanel below)
  const items = shown.map((panel) => ({panel, key: JSON.stringify([String(panel.name),
    definitions.get(String(panel.name)) !== undefined])}));
  patchChildren(box, items, ({panel}) => {
    const name = String(panel.name), summary = element("summary", null, name), code = definitions.get(name);
    const body = element("div", "panel-body");
    // Themes place and style each panel by its name
    const details = element("details", "panel", [summary, body],
      {dataset: {panel: name}, open: !closedPanels.has(name)});
    details.showPanel = (panel) => {
      if (panel.error !== undefined) body.replaceChildren(element("div", "problem", String(panel.error)));
      else patchWidgets(body, panel.parts);
    };
    if (code !== undefined) {
      summary.prepend(element("button", "panel-edit", "Edit", {
        title: "Propose a change to this panel",
        // Keep the click from opening or closing the panel too
        onclick: (e) => { e.preventDefault(); proposeEdit(definitions.get(name)); },
      }));
    }
    details.addEventListener("toggle", () => {
      // Showing a new open panel fires this event too, and then nothing changes
      if (details.open !== closedPanels.has(name)) return;
      details.open ? closedPanels.delete(name) : closedPanels.add(name);
      save("nomic-closed-panels", JSON.stringify([...closedPanels]));
    });
    details.showPanel(panel);
    return details;
  }, (item) => item.key, (node, _, {panel}) => {
    node.showPanel(panel);
    return node;
  });
}

export function initPanels() {
  on("rules", (msg) => setPanelDefinitions(msg.panels));
  on("panels", (msg) => showPanels(msg.panels));
}
