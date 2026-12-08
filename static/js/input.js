import {$} from "./dom.js";
import {send} from "./connection.js";
import {on} from "./events.js";
import {NomsuEditor} from "./editor.js";
import {updateHint} from "./completion.js";
import {referencesIn} from "./lib/references.js";
import {withDisplayText, referencesAsHTML} from "./refs.js";

// The console at the bottom of every page, where people run code (see editor.js). The
// console starts collapsed. Open, it shows the results of the code that you ran (see
// log.js) above the box to type code in. Enter runs finished code, and Ctrl+Up and
// Ctrl+Down go through the code run before. Ctrl+` opens and closes the console.
let history = [], historyPos = 0, draft = "";

// The editor (see NomsuEditor), which initInput makes
let codeEditor = null;

// Whether the console is open
const isOpen = () => !$("console-body").hidden;

// Open or close the console. An open console shows its newest results.
function showConsole(open) {
  $("console-body").hidden = !open;
  $("console").classList.toggle("open", open);
  $("console-toggle").setAttribute("aria-expanded", String(open));
  if (open) $("console-log").scrollTop = $("console-log").scrollHeight;
}

// Put some text in the editor in place of the editor's text, and open the console. Undo
// brings the old text back. References in the text show as they do elsewhere, like people
// as their names (see forEditor).
function editAgain(text) {
  showConsole(true);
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
  // A theme where the window scrolls can keep a box above the console (see --console-height
  // in themes/facebook.css)
  new ResizeObserver(() => {
    document.documentElement.style.setProperty("--console-height", $("console").offsetHeight + "px");
  }).observe($("console"));
  on("run code", (text) => run(text));
  on("edit code", editAgain);
  // The console opens to show a result (see log.js)
  on("show console", () => showConsole(true));
  $("console-toggle").addEventListener("click", () => {
    showConsole(!isOpen());
    if (isOpen()) codeEditor.area.focus();
  });
  document.addEventListener("keydown", (e) => {
    if (e.key !== "`" || !e.ctrlKey || e.altKey || e.metaKey) return;
    e.preventDefault();
    showConsole(!isOpen());
    if (isOpen()) codeEditor.area.focus();
  });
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
