import {$, element, load, save} from "./dom.js";
import {widgetElements} from "./widgets.js";

// Panels that the rules define, which the server sends as a list of {name, parts}, where
// parts are its widgets (see widgets.js), which is empty when the panel is hidden, or
// {name, error}. Which panels you've closed is remembered by name.
let closedPanels = new Set();
try { closedPanels = new Set(JSON.parse(load("nomic-closed-panels") || "[]")); } catch {}

export function showPanels(panels) {
  const box = $("game");
  const shown = (panels || []).filter((p) => p && (p.error !== undefined || (Array.isArray(p.parts) && p.parts.length)));
  if (!shown.length) return box.replaceChildren(element("p", null, "The rules don't show anything here yet."));
  box.replaceChildren(...shown.map((panel) => {
    const name = String(panel.name), details = element("details", "panel"), body = element("div", "panel-body");
    details.open = !closedPanels.has(name);
    details.append(element("summary", null, name), body);
    details.addEventListener("toggle", () => {
      // Opening a new panel fires this too, which changes nothing
      if (details.open !== closedPanels.has(name)) return;
      details.open ? closedPanels.delete(name) : closedPanels.add(name);
      save("nomic-closed-panels", JSON.stringify([...closedPanels]));
    });
    if (panel.error !== undefined) body.append(element("div", "problem", String(panel.error)));
    else body.append(...widgetElements(panel.parts));
    return details;
  }));
}
