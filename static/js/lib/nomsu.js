import {escapeHTML} from "./html.js";
import {referenceAt} from "./references.js";

// Syntax highlighting for Nomsu 8 (see nomsu.8.peg). The highlighter is a lexer rather
// than a parser. The lexer only tells words, operators, values, text, and comments apart.
// The lexer tracks nesting well enough to know when text interpolations end.
export const NOMSU_WORD_CHAR = "[A-Za-z0-9_\\u0080-\\u21FF\\u2300-\\u29FF\\u2B00-\\uFFFF]";
// A variable's name, like the "x" in "$x"
export const NOMSU_WORD = new RegExp(NOMSU_WORD_CHAR + "+", "y");
// Apostrophes count as letters in words, but not in variable names, so "$user's" is $user
// and "'s"
const NOMSU_PLAIN_WORD = new RegExp("(?:'|" + NOMSU_WORD_CHAR + ")+", "y");
const NOMSU_OP = /[#'`~@^&*+=<>?/%!|\\\-\u2200-\u22FF\u2A00-\u2AFF]+/y;
// There are no negative numbers: "-1" is the operator "-" and the number 1
export const NOMSU_NUM = /0x[0-9a-fA-F]+(?:_+[0-9a-fA-F]+)*|[0-9]+(?:_+[0-9]+)*(?:\.[0-9]+(?:_+[0-9]+)*)?/y;
// A number like ".5". This kind of number can't come right after a value, since a "."
// after a value gets a key.
const NOMSU_DOT_NUM = /\.[0-9]+(?:_+[0-9]+)*/y;
const VALUE_END = /[A-Za-z0-9_)}"`'\u0080-\uFFFF]/;
// A person in code, like (Person "guest:alice"). The match's first group is the person's
// ID.
const PERSON_CODE = /\(Person "([^"\n$]+)"\)/y;
// `links` can be a Map. Each key of `links` is the start of some words, and each value's
// format is {stop, rule, defined, action}. The words from the key to `stop` link to the
// rule `rule`. `defined` is the place in the rule that defines the words, as a [start,
// stop] pair of byte offsets, if it's known. `action` is the place of the action that
// contains the words, in the same format. The editor passes `ranges` (see refRanges in
// editor.js). In the editor, the shown text has to line up with the typed text. So a
// range shows as a pill with the typed text, and so does every other reference, like
// (Proposal 15). Elsewhere, a person shows as the HTML that `personHTML(id, raw)` gives
// (see people.js), and other references show as pills. Without `personHTML`, a person
// shows as a pill too.
export function highlightNomsu(src, {links, ranges, personHTML} = {}) {
  const editing = ranges !== undefined;
  ranges = ranges || [];
  let html = "", i = 0, nextRange = 0;
  const stack = [{mode: "code"}];
  // Add the next `len` characters to the output with the class `cls`
  const take = (cls, len) => {
    const text = escapeHTML(src.slice(i, i + len));
    const link = links && (cls === "word" || cls === "op") && links.get(i);
    if (link && link.stop === i + len)
      html += `<span class="nt-${cls} def" data-rule="${link.rule}" data-defined="${link.defined || ""}"`
        + ` data-action="${link.action}"`
        + ` title="Rule ${link.rule}">${text}</span>`;
    else html += cls ? `<span class="nt-${cls}">${text}</span>` : text;
    i += len;
  };
  const match = (re, pos = i) => { re.lastIndex = pos; const m = re.exec(src); return m ? m[0].length : 0; };
  // A person in code. The person shows as `personHTML` makes them, except in the editor.
  // References in text, like "(Person "guest:alice")" in quotes, show as written.
  const person = (re) => {
    if (editing || !personHTML) return false;
    re.lastIndex = i;
    const m = re.exec(src);
    if (!m) return false;
    html += personHTML(m[1], m[0]);
    i += m[0].length;
    return true;
  };
  // A run of text up to one of `stops`
  const textRun = (stops) => take("text", Math.max(1, src.slice(i).search(stops)));
  const lineStart = (pos) => src.lastIndexOf("\n", pos - 1) + 1;
  const eol = (pos) => { const e = src.indexOf("\n", pos); return e < 0 ? src.length : e; };
  // In text, "$$" is a dollar sign, "$(...)" is code, and "$name" is a variable with any
  // keys after it, like "$t.x.1"
  const interpolation = () => {
    let n;
    // The length of a key after a ".". A key is a name, a number, or a variable.
    const key = (pos) => match(NOMSU_WORD, pos) || (src[pos] === "$" && (n = match(NOMSU_WORD, pos + 1)) ? n + 1 : 0);
    if (src.startsWith("$$", i)) take("esc", 2);
    // The code in "$(...)" ends at the first ")", so it has no parentheses in it
    else if (src.startsWith("$(", i)) { take("esc", 2); stack.push({mode: "code", close: ")", cls: "esc"}); }
    else if ((n = match(NOMSU_WORD, i + 1))) {
      take("var", 1 + n);
      while (src[i] === ".") {
        if (src[i + 1] === "(") {
          take("punct", 1); take("esc", 1);
          stack.push({mode: "code", close: ")", cls: "esc"});
          break;
        }
        if (!(n = key(i + 1))) break;
        take("punct", 1);
        take(src[i] === "$" ? "var" : "key", n);
      }
    }
    else return false;
    return true;
  };

  if (src.startsWith("#!")) take("comment", eol(0));
  while (i < src.length) {
    while (nextRange < ranges.length && ranges[nextRange].start < i) nextRange++;
    const range = ranges[nextRange];
    if (range && range.start === i) {
      const kind = referenceAt(range.text, 0)?.kind || "";
      html += `<span class="nt-ref" data-kind="${escapeHTML(kind)}">${escapeHTML(src.slice(range.start, range.end))}</span>`;
      i = range.end;
      continue;
    }
    const top = stack[stack.length - 1], c = src[i];
    if (top.mode === "text") {
      // Text in quotes ends at the closing quote. Text after "|" ends at the end of the
      // line.
      if (c === '"' && top.quote) { take("text", 1); stack.pop(); }
      else if (c === "\n") stack.pop(); // The end of "|" text, or text that's missing its closing quote
      else if (c === "$" && interpolation()) { /* interpolation() took it */ }
      else textRun(top.quote ? /["$\n]|$/ : /[$\n]|$/);
    } else {
      let n;
      if (c === " " || c === "\n" || c === "\t" || c === "\r") take(null, 1);
      // A comment is a line that starts with "#", or comes after a ":", "(", or "{" that
      // ends a line
      else if (c === "#" && !top.cls && /(^|[:({])\s*$/.test(src.slice(lineStart(i), i))) take("comment", eol(i) - i);
      else if (src.startsWith("..", i) && !src.slice(lineStart(i), i).trim()) take("punct", 2);
      else if (c === '"') { take("text", 1); stack.push({mode: "text", quote: true}); }
      else if (c === "|") { take("text", 1); stack.push({mode: "text"}); }
      // Text in backticks has no variables
      else if (c === "`") { const end = src.slice(i + 1, eol(i)).indexOf("`"); take("text", end < 0 ? eol(i) - i : end + 2); }
      else if (c === "$") take("var", 1 + match(NOMSU_WORD, i + 1));
      else if (/[0-9]/.test(c) && (n = match(NOMSU_NUM))) take("num", n);
      else if (c === "." && !VALUE_END.test(src[i - 1] || "") && (n = match(NOMSU_DOT_NUM))) take("num", n);
      else if (c === ".") {
        take("punct", 1);
        if ((n = match(NOMSU_WORD)) && !/[0-9]/.test(src[i])) take("key", n);
      }
      else if (c === "(" && person(PERSON_CODE)) { /* person() took it */ }
      else if (c === "(" && (n = referenceAt(src, i))) {
        html += `<span class="nt-ref" data-kind="${escapeHTML(n.kind)}">${escapeHTML(n.text)}</span>`;
        i += n.length;
      }
      else if (c === "(" && top.cls) take("punct", 1);
      else if (c === "(" || c === "{") { take("punct", 1); stack.push({mode: "code", close: c === "(" ? ")" : "}"}); }
      else if ((c === ")" || c === "}") && top.close === c) { take(top.cls || "punct", 1); stack.pop(); }
      else if (":,)}".includes(c)) take("punct", 1);
      else if ((n = match(NOMSU_PLAIN_WORD))) take("word", n);
      else if ((n = match(NOMSU_OP))) take("op", n);
      else take(null, 1);
    }
  }
  return html;
}

// Some text as a Nomsu text literal. Text has no escapes in Nomsu, so each line of the
// text goes after a "|", and "$$" is a dollar sign (see nomsu.8.peg).
export function nomsuText(text) {
  if (text === "") return '""';
  const lines = text.replace(/\r\n?/g, "\n").split("\n");
  return "(\n" + lines.map((line) => "    |" + line.replaceAll("$", () => "$$")).join("\n") + "\n)";
}
