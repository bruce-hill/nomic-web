import {$} from "./dom.js";
import {send} from "./connection.js";
import {on} from "./events.js";
import {NomsuEditor} from "./editor.js";
import {updateHint} from "./completion.js";
import {showPage} from "./sidebar.js";
import {referencesIn} from "./lib/references.js";
import {withDisplayText, referencesAsHTML} from "./refs.js";

// The editor at the bottom of the page, where people type code to run (see editor.js).
// People chat with the rules' views instead, like the box at the end of a post's page.
// Enter sends finished code, and Ctrl+Up and Ctrl+Down go through the code sent before.
let history = [], historyPos = 0, draft = "";

// The editor (see NomsuEditor), which initInput makes
export let codeEditor = null;

// Put some text in the editor in place of the editor's text. Undo brings the old text
// back. References in the text show as they do elsewhere, like people as their names (see
// forEditor).
function editAgain(text) {
  codeEditor.area.focus();
  codeEditor.area.select();
  codeEditor.typeWithReferences(text, true);
  updateHint(codeEditor);
}

// Send code to run, from the editor or from a button. Returns whether the code was sent.
// Only you see code that you run and its output.
function run(text) {
  if (!text.trim()) return false;
  if (!send(text)) return false;
  if (history[history.length - 1] !== text) history.push(text);
  historyPos = history.length;
  return true;
}

function submit() {
  if (!run(codeEditor.text().trimEnd())) return;
  // The log shows the result of the sent code
  showPage("posts");
  codeEditor.setText("");
  updateHint(codeEditor);
}

// Ctrl+Up and Ctrl+Down put earlier sent code in the editor. Going past the last sent code
// brings back the code that was being typed. Returns whether the key went through the
// history.
function goThroughHistory(e) {
  if (!(e.ctrlKey || e.metaKey) || (e.key !== "ArrowUp" && e.key !== "ArrowDown")) return false;
  e.preventDefault();
  if (historyPos === history.length) draft = codeEditor.text();
  historyPos = Math.max(0, Math.min(history.length, historyPos + (e.key === "ArrowUp" ? -1 : 1)));
  codeEditor.setText(historyPos === history.length ? draft : history[historyPos]);
  return true;
}

export function initInput() {
  on("run code", (text) => run(text));
  on("edit code", editAgain);
  on("welcome", () => $("send").disabled = false);
  on("closed", () => $("send").disabled = true);
  codeEditor = new NomsuEditor({
    area: $("code"), highlight: $("code-hl"), hints: $("completions"), submitOnEnter: true,
    onSubmit: submit, onKeydown: goThroughHistory,
  });
  $("editor").addEventListener("submit", (e) => { e.preventDefault(); submit(); codeEditor.area.focus(); });

  // Text copied from the page has references (see lib/references.js) in two forms. The
  // plain text has the references as they're shown, like "@Alice Aardvark". The HTML also
  // marks each reference with its text, and pasting into an editor reads those marks. A
  // selection includes the references' hidden text (see referenceNode in format.js).
  // Code, like a proposal's, is copied as plain text unchanged, since that text is what
  // runs. An editor copies its own text (see NomsuEditor.copy).
  document.addEventListener("copy", (e) => {
    if (e.target.closest && e.target.closest("textarea, input")) return;
    const selection = document.getSelection(), text = String(selection);
    if (!referencesIn(text).length) return;
    const inCode = (node) => node && (node.nodeType === Node.ELEMENT_NODE ? node : node.parentElement)
      ?.closest("pre, code");
    e.preventDefault();
    const asCode = inCode(selection.anchorNode) && inCode(selection.focusNode);
    e.clipboardData.setData("text/plain", asCode ? text : withDisplayText(text));
    e.clipboardData.setData("text/html", referencesAsHTML(text));
  });
}
