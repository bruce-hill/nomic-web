// AI-assisted drafts of proposals. A player describes a proposal, and the drafting helper
// asks a language model for the proposal's code (see draft.lua). The dialog shows the
// model's answer as the answer arrives. The finished draft goes in the editor after
// "propose:", so the player can read and change it before sending it. The page also checks
// the draft with "check proposal:". If the check finds problems, the check's row in the
// log has a button that asks for a fixed draft (see fixButton).
import {$, element} from "./dom.js";
import {code, editorText, setEditorText} from "./editor.js";
import {send} from "./connection.js";

// The helper's URL, or null if the server doesn't offer drafts
let url = null;
// The last draft and the description that it came from. The format is {description,
// code, check}. `check` is the code that the page sent to check the draft.
let last = null;
// The draft and problems that the next request should fix, or null. The format is {code,
// problems}.
let fixing = null;
// The number of requests so far. Closing the dialog counts as a request, so the answer to
// an earlier request doesn't replace the editor's text.
let requests = 0;
// The controller that stops the request in progress, if there is one
let controller = null;

const indent = (text) => text.replace(/^(?=.)/gm, "    ");

// The code in the editor without a "propose:" around it. The result is the editor's
// text if the text isn't one proposal.
function proposalCode() {
  const text = editorText().trim();
  const m = text.match(/^propose:[ \t]*\n([\s\S]*)$/);
  if (!m || !m[1].split("\n").every((line) => !line.trim() || line.startsWith("    "))) return text;
  return m[1].replace(/^ {4}/gm, "");
}

// Offer drafts from the helper at `helperURL`, or stop offering drafts if `helperURL` is
// null. A guest's requests carry the guest's name, like the guest's connection does.
export function setDraftURL(helperURL, id) {
  url = helperURL || null;
  if (url && id.startsWith("guest:")) url += `?name=${encodeURIComponent(id.slice("guest:".length))}`;
  $("draft-row").classList.toggle("hidden", !url);
}

function openDialog(description, fix) {
  fixing = fix;
  const start = fix ? fix.code : proposalCode();
  $("draft-description").value = description;
  $("draft-note").textContent = fix
    ? `The new draft will fix the problems that checking found: ${fix.problems.join(" ")}`
    : start ? "The draft will start from the code in the editor." : "";
  $("draft-error").textContent = "";
  $("draft-preview").classList.add("hidden");
  $("draft").showModal();
  $("draft-description").focus();
}

// Call `onLine` with each JSON value in a response's body, as the lines arrive
async function readLines(response, onLine) {
  const reader = response.body.pipeThrough(new TextDecoderStream()).getReader();
  let unread = "";
  for (;;) {
    const {value, done} = await reader.read();
    if (done) break;
    const lines = (unread + value).split("\n");
    unread = lines.pop();
    for (const line of lines) if (line.trim()) onLine(JSON.parse(line));
  }
  if (unread.trim()) onLine(JSON.parse(unread));
}

// Show the language model's answer as it arrives. The model's reasoning shows faded
// until the model starts writing the answer.
function showPiece(piece) {
  const preview = $("draft-preview");
  if (piece.content && preview.querySelector(".reasoning")) preview.replaceChildren();
  if (piece.reasoning && !preview.querySelector(".reasoning")) preview.replaceChildren(element("span", "reasoning"));
  if (piece.reasoning) preview.lastChild.append(piece.reasoning);
  else if (piece.content) preview.append(piece.content);
  preview.classList.remove("hidden");
  preview.scrollTop = preview.scrollHeight;
  $("draft-status").textContent = piece.reasoning ? "The language model is thinking." : "The language model is writing.";
}

async function request() {
  const description = $("draft-description").value.trim();
  if (!description) return;
  const number = ++requests;
  controller = new AbortController();
  const start = fixing ? fixing.code : proposalCode();
  const body = {description, code: start || undefined, problems: fixing ? fixing.problems : undefined};
  $("draft-submit").disabled = true;
  $("draft-error").textContent = "";
  $("draft-preview").replaceChildren();
  $("draft-preview").classList.add("hidden");
  $("draft-status").textContent = "Asking the language model for a draft.";
  $("draft-status").classList.add("working");
  let answer = {};
  try {
    // A text/plain body keeps the request simple for CORS (see --page-origin in draft.lua)
    const response = await fetch(url, {method: "POST", headers: {"content-type": "text/plain"},
      body: JSON.stringify(body), signal: controller.signal});
    await readLines(response, (line) => {
      if (line.code || line.error) answer = line;
      else if (number === requests) showPiece(line);
    });
  } catch {
    answer = {error: "The drafting helper stopped answering. Try again later."};
  }
  if (number !== requests) return;
  $("draft-submit").disabled = false;
  $("draft-status").textContent = "";
  $("draft-status").classList.remove("working");
  if (!answer.code) {
    $("draft-error").textContent = answer.error || "The drafting helper didn't send a draft. Try again.";
    return;
  }
  last = {description, code: answer.code, check: "check proposal:\n" + indent(answer.code)};
  fixing = null;
  $("draft").close();
  setEditorText("propose:\n" + indent(answer.code));
  code.focus();
  send(last.check);
}

// The drafting helper takes at most 8KB of problems (see MAX_PROBLEMS in lib/drafting.lua).
// A character can take up to 3 bytes in UTF-8, so the page keeps at most 2,500 characters.
const MAX_PROBLEM_CHARS = 2500;

// The first problems, cut short to fit in a request
function trimProblems(problems) {
  const kept = [];
  let room = MAX_PROBLEM_CHARS;
  for (const problem of problems) {
    if (room <= 0) break;
    kept.push(problem.length > room ? problem.slice(0, room) + "…" : problem);
    room -= problem.length;
  }
  return kept;
}

// A button that asks for a fixed draft, for the row of a run with problems. The result is
// null unless the run checked the last draft.
export function fixButton(runCode, problems) {
  if (!url || !last || runCode !== last.check) return null;
  const button = element("button", "edit-run", "Fix with AI-assisted Draft");
  button.type = "button";
  button.title = "Ask for a new draft without these problems";
  const draft = last;
  button.addEventListener("click", () => openDialog(draft.description, {code: draft.code, problems: trimProblems(problems)}));
  return button;
}

export function initDraft() {
  $("draft-open").addEventListener("click", () => openDialog(last ? last.description : "", null));
  $("draft").querySelector("form").addEventListener("submit", (e) => {
    e.preventDefault();
    request();
  });
  $("draft").addEventListener("close", () => {
    requests++;
    // Stopping the request also stops the drafting helper's request to the language model
    if (controller) controller.abort();
    controller = null;
    $("draft-submit").disabled = false;
    $("draft-status").textContent = "";
    $("draft-status").classList.remove("working");
  });
  $("draft-cancel").addEventListener("click", () => $("draft").close());
}
