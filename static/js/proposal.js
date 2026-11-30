// The composer, a dialog that starts a post. A player writes a topic and a body, and can
// add a proposal's code. A post without code is published at once, with "start a post
// about $topic" or "start a post about $topic saying $body" (see rules/05-posts.nom). For
// a post with code, the player clicks Next. Next checks the code with "check proposal:"
// and shows the second step. If the check found problems, the second step shows them, and
// the player goes back to fix the code. Otherwise, the second step shows a preview of the
// post and a button that publishes it with "start a post about $topic saying $body
// proposing: $code" (see rules/06-proposals.nom). Publishing opens the new post's thread.
// Closing the dialog leaves the page as it was. The drafting helper can write the code
// from the description, and it can fix the code after a check finds problems (see
// draft.lua). The browser keeps the draft, so the draft survives a reload.
import {$, element, load, save} from "./dom.js";
import {on} from "./events.js";
import {send} from "./connection.js";
import {widgetElements} from "./widgets.js";
import {formatMessage, withReferences} from "./format.js";
import {captureRun} from "./log.js";
import {showPage} from "./sidebar.js";
import {NomsuEditor, forEditor} from "./editor.js";
import {referencesIn} from "./lib/references.js";
import {threadAddress} from "./messages.js";

const title = $("proposal-title"), description = $("proposal-description");
const dialog = $("propose");
const DRAFT_KEY = "nomic-proposal-draft";

// The editor of the proposal's code (see NomsuEditor). The code is a rule, so the rules'
// actions fit everywhere. Enter always starts a new line, and Ctrl+Enter goes on to the
// next step. initProposalEditor makes the editor after every module has loaded, since
// editor.js imports modules that import this one.
let code = null;

// The drafting helper's URL, or null if the server doesn't offer drafts
let url = null;
// The problems that the last check found in some code, for "Fix with AI", or null. The
// format is {code, problems}.
let failed = null;
// What the editor is waiting for: "check", "publish" or "draft", or null
let busy = null;
// The controller that stops the drafting helper's answer, while the helper is answering
let controller = null;

const indent = (text) => text.replace(/^(?=.)/gm, "    ");
// The code with its references, without blank lines or spaces at the end
const proposalCode = () => code.text().replace(/\s+$/, "");

// Some text as a Nomsu text literal. Text has no escapes in Nomsu, so each line of the
// text goes after a "|", and "$$" is a dollar sign (see nomsu.8.peg).
function nomsuText(text) {
  if (text === "") return '""';
  const lines = text.replace(/\r\n?/g, "\n").split("\n");
  return "(\n" + lines.map((line) => "    |" + line.replaceAll("$", () => "$$")).join("\n") + "\n)";
}

// The draft that the browser keeps, as JSON
let saved = null;

// Keep the draft in the browser. Returns whether the draft changed.
function saveDraft() {
  const draft = JSON.stringify({title: title.value, description: description.value, code: code.text()});
  if (draft === saved) return false;
  saved = draft;
  save(DRAFT_KEY, draft);
  return true;
}

function loadDraft() {
  let draft = null;
  try { draft = JSON.parse(load(DRAFT_KEY) || "null"); } catch {}
  title.value = String(draft?.title || "");
  description.value = String(draft?.description || "");
  code.setText(String(draft?.code || ""));
}

// Put some code in the editor in place of its code. Undo brings the old code back.
function replaceCode(text) {
  code.area.focus();
  code.area.select();
  code.typeWithReferences(text);
}

// The line under the code says what the editor is doing, or what the player has to do
function setStatus(text, working = false) {
  $("proposal-status").textContent = text;
  $("proposal-status").classList.toggle("working", working);
}

function updateButtons() {
  const next = $("proposal-next"), drafting = $("proposal-draft-code");
  next.textContent = busy === "check" ? "Checking…" : proposalCode().trim() ? "Next" : "Post";
  next.disabled = !!busy;
  drafting.textContent = busy === "draft" ? "Stop" : proposalCode() ? "Redraft the code with AI" : "Draft the code with AI";
  drafting.disabled = !!busy && busy !== "draft";
}

// The editor shows the people's names again after someone changes their name (see
// renderEditors in editor.js). Only a change to the draft clears the status.
function changed() {
  if (!saveDraft()) return;
  updateButtons();
  if (!busy) setStatus("");
}

// Send a request and wait for its result (see captureRun). Returns whether the request
// was sent.
function request(kind, text, done) {
  busy = kind;
  updateButtons();
  captureRun(text, (result) => {
    busy = null;
    updateButtons();
    done(result);
  });
  if (send(text)) return true;
  captureRun(null);
  busy = null;
  updateButtons();
  setStatus("You're offline. Reconnect, and then try again.");
  return false;
}

// A check's report has the rules' replies, without the buttons that put code in the
// chat's editor
function replyElements(replies) {
  return replies.map((reply) => {
    const view = element("div", "widgets");
    view.append(...widgetElements((reply.parts || []).filter((part) => !(part.kind === "button" && part.fill))));
    return view;
  });
}

function problemElements(problems) {
  return problems.map((text) => {
    const problem = element("div", "problem");
    problem.append(...withReferences(text));
    return problem;
  });
}

// Show a step of the dialog: "edit" or "preview". The preview's buttons depend on the
// preview (see showProblems and showPreview).
function showStep(step) {
  const editing = step === "edit";
  $("propose-edit").classList.toggle("hidden", !editing);
  $("propose-preview").classList.toggle("hidden", editing);
  for (const id of ["proposal-discard", "proposal-cancel", "proposal-next"]) $(id).classList.toggle("hidden", !editing);
  $("proposal-back").classList.toggle("hidden", editing);
  if (editing) {
    $("propose-title").textContent = "New post";
    $("proposal-publish").classList.add("hidden");
    $("proposal-fix").classList.add("hidden");
  }
}

// Show some problems, and a way back to editing
function showProblems(heading, problems) {
  $("propose-title").textContent = heading;
  $("propose-preview").replaceChildren(...problemElements(problems));
  showStep("preview");
  $("proposal-publish").classList.add("hidden");
  // Only a check's problems are in the code, so only a check's problems can be fixed
  $("proposal-fix").classList.toggle("hidden", !url || !failed);
  $("proposal-back").focus();
}

// Show a preview of the proposal and the button that publishes it
function showPreview(replies) {
  const heading = element("h3", "proposal-preview-name", title.value.trim());
  const proposing = element("p", null, "This post has a proposal, and everyone can vote on it.");
  const about = element("div", "proposal-preview-description");
  about.append(formatMessage(description.value.trim()));
  $("propose-title").textContent = "Publish this post?";
  $("propose-preview").replaceChildren(heading, ...(description.value.trim() ? [about] : []), proposing,
    ...replyElements(replies));
  showStep("preview");
  $("proposal-publish").classList.remove("hidden");
  $("proposal-publish").disabled = false;
  $("proposal-publish").textContent = "Publish";
  $("proposal-publish").focus();
}

// Go back from the preview to editing
function back() {
  showStep("edit");
  code.area.focus();
}

// Publish a post without code at once. Check a post's proposal and show the result in the
// dialog's second step. The post needs a topic first.
function next() {
  if (busy) return;
  if (!title.value.trim()) {
    setStatus("Give the post a topic first.");
    return title.focus();
  }
  const checking = proposalCode();
  if (!checking.trim()) return publish();
  if (!request("check", "check proposal:\n" + indent(checking), ({problems, replies}) => {
    setStatus("");
    // A player who closed the dialog during the check comes back to the first step
    if (!dialog.open) return;
    failed = problems.length ? {code: checking, problems} : null;
    if (problems.length) showProblems("The check found a problem", problems);
    else showPreview(replies);
  })) return;
  setStatus("Checking the proposal.", true);
}

// The request that starts the post. A post with no body is just the topic, and a post
// with a proposal and no body says the topic.
function postRequest() {
  const topic = title.value.trim(), body = description.value.trim(), proposal = proposalCode();
  if (proposal.trim()) {
    return `start a post about ${nomsuText(topic)} saying ${nomsuText(body)} proposing:\n` + indent(proposal);
  }
  return body ? `start a post about ${nomsuText(topic)} saying ${nomsuText(body)}` : `start a post about ${nomsuText(topic)}`;
}

function publish() {
  if (!request("publish", postRequest(), ({problems, replies}) => {
    if (problems.length) return showProblems("The post wasn't published", problems);
    dialog.close();
    clear();
    // The rules tell the author the new post's number (see (start a post about $topic by
    // $person saying $body)), and the page opens the post's thread
    const told = replies.flatMap((reply) => reply.parts || []).map((part) => part.text || "").join("\n");
    const made = referencesIn(told).find((ref) => ref.kind === "Post");
    if (made) location.hash = threadAddress(made.text);
    else showPage("chat");
  })) return;
  $("proposal-publish").disabled = true;
  $("proposal-publish").textContent = "Publishing…";
}

function clear() {
  title.value = description.value = "";
  failed = null;
  code.setText("");
}

// The drafting helper takes at most 8KB of problems (see MAX_PROBLEMS in
// lib/drafting.lua). A character can take up to 3 bytes in UTF-8, so the page keeps at
// most 2,500 characters.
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

// Show the language model's answer under the code as the answer arrives. The model's
// reasoning shows faded until the model starts writing the answer.
function showPiece(preview, piece) {
  if (piece.content && preview.querySelector(".reasoning")) preview.replaceChildren();
  if (piece.reasoning && !preview.querySelector(".reasoning")) preview.replaceChildren(element("span", "reasoning"));
  if (piece.reasoning) preview.lastChild.append(piece.reasoning);
  else if (piece.content) preview.append(piece.content);
  preview.classList.remove("hidden");
  preview.scrollTop = preview.scrollHeight;
  setStatus(piece.reasoning ? "The language model is thinking." : "The language model is writing.", true);
}

// Ask the drafting helper for the code, from the description. The helper starts from the
// code in the editor, if there is some. A fix also sends the problems that the last check
// found in that code.
async function draft(fix) {
  const wanted = description.value.trim();
  if (!wanted) {
    setStatus("Describe the proposal first. The language model writes the code from the description.");
    return description.focus();
  }
  if (!url || busy) return;
  const start = proposalCode();
  const body = {description: wanted, code: start || undefined,
    problems: fix && failed && failed.code === start ? trimProblems(failed.problems) : undefined};
  busy = "draft";
  controller = new AbortController();
  updateButtons();
  setStatus("Asking the language model for a draft.", true);
  const preview = $("proposal-ai-preview");
  preview.replaceChildren();
  let answer = {};
  try {
    // A text/plain body keeps the request simple for CORS (see --page-origin in
    // draft.lua)
    const response = await fetch(url, {method: "POST", headers: {"content-type": "text/plain"},
      body: JSON.stringify(body), signal: controller.signal});
    await readLines(response, (line) => {
      if (line.code || line.error) answer = line;
      else showPiece(preview, line);
    });
  } catch (e) {
    answer = e.name === "AbortError" ? {stopped: true} : {error: "The drafting helper stopped answering. Try again later."};
  }
  busy = controller = null;
  preview.classList.add("hidden");
  updateButtons();
  if (!answer.code) {
    setStatus(answer.stopped ? "" : answer.error || "The drafting helper didn't send a draft. Try again.");
    return;
  }
  replaceCode(answer.code);
  setStatus("The language model wrote the code. Read the code, and then click Next.");
}

// Offer drafts from the helper at `helperURL`, or stop offering drafts if `helperURL` is
// null. A guest's requests carry the guest's name, like the guest's connection does.
function setDraftURL(helperURL, id) {
  url = helperURL || null;
  if (url && id.startsWith("guest:")) url += `?name=${encodeURIComponent(id.slice("guest:".length))}`;
  $("proposal-draft-code").classList.toggle("hidden", !url);
}

// Stop waiting for the server, like after the connection closes
function stopWaitingForServer() {
  if (busy !== "check" && busy !== "publish") return;
  captureRun(null);
  busy = null;
  updateButtons();
  showStep("edit");
  setStatus("The connection closed. Reconnect, and then try again.");
}

// The proposal's section is open while the draft has code
function showProposal() {
  $("proposal-section").open = !!proposalCode().trim();
}

// Open the dialog at its first step
function open() {
  showStep("edit");
  if (!dialog.open) dialog.showModal();
}

// Open the editor, with the cursor in the first field. A draft from a button, like a
// button that revises a proposal, replaces the editor's draft. The format is {title,
// description, code}, and a field that isn't text is empty. The person can keep a draft
// that has something in it.
function openProposalEditor(draft) {
  const text = (value) => typeof value === "string" ? value : "";
  if (draft && (title.value.trim() || description.value.trim() || proposalCode().trim())
      && !confirm("Replace the draft in the composer? You can't get the old draft back.")) return;
  open();
  if (draft) {
    title.value = text(draft.title);
    description.value = text(draft.description);
    failed = null;
    code.setText(text(draft.code));
  }
  showProposal();
  title.focus();
}

// Open the editor with some code from a rule added to the proposal's code, so the player
// can change it, and select the added code. If the proposal already has the code on lines
// of its own, the editor selects that code.
export function proposeEdit(text) {
  open();
  $("proposal-section").open = true;
  const {area} = code;
  area.focus();
  const shown = forEditor(text).text, found = `\n${area.value}\n`.indexOf(`\n${shown}\n`);
  if (found >= 0) return area.setSelectionRange(found, found + shown.length);
  area.setSelectionRange(area.value.length, area.value.length);
  if (area.value.trim()) code.typeText(area.value.endsWith("\n") ? "\n" : "\n\n");
  const start = area.selectionStart;
  code.typeWithReferences(text);
  area.setSelectionRange(start, area.selectionStart);
}

export function initProposalEditor() {
  on("welcome", (msg) => setDraftURL(msg.draft_url, msg.id));
  on("closed", stopWaitingForServer);
  on("open proposal editor", openProposalEditor);
  code = new NomsuEditor({
    area: $("proposal-code"), highlight: $("proposal-code-hl"), hints: $("proposal-completions"), rulesOnly: true,
    onSubmit: next, onChange: changed,
  });
  loadDraft();
  showProposal();
  updateButtons();
  for (const field of [title, description]) field.addEventListener("input", changed);
  $("new-proposal").addEventListener("click", () => openProposalEditor());
  $("proposal-next").addEventListener("click", next);
  $("proposal-publish").addEventListener("click", publish);
  $("proposal-back").addEventListener("click", back);
  $("proposal-fix").addEventListener("click", () => {
    back();
    draft(true);
  });
  $("proposal-draft-code").addEventListener("click", () => busy === "draft" ? controller.abort() : draft(false));
  $("proposal-cancel").addEventListener("click", () => dialog.close());
  // Discarding the draft closes the dialog too
  $("proposal-discard").addEventListener("click", () => {
    if (title.value || description.value || code.area.value) {
      if (!confirm("Discard this draft? You can't get it back.")) return;
    }
    clear();
    dialog.close();
  });
  // Enter in the title doesn't close the dialog. Cancel and Escape close it, and the
  // browser keeps the draft. Closing the dialog stops the drafting helper's answer, and
  // stopping the answer also stops the helper's request to the language model.
  dialog.querySelector("form").addEventListener("submit", (e) => e.preventDefault());
  dialog.addEventListener("close", () => { if (controller) controller.abort(); });
}
