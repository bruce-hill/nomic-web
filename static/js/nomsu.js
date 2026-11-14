import {escapeHTML} from "./dom.js";
import {knownNames, PERSON_TEXT, PERSON_CODE, personHTML} from "./people.js";

// Syntax highlighting for Nomsu 8 (see nomsu.8.peg). This is a lexer rather than a parser:
// it only tells words, operators, values, text, and comments apart, and tracks nesting well
// enough to know when text interpolations and multi-line texts end.
export const NOMSU_WORD_CHAR = "[A-Za-z0-9_\\u0080-\\u21FF\\u2300-\\u29FF\\u2B00-\\uFFFF]";
export const NOMSU_WORD = new RegExp(NOMSU_WORD_CHAR + "+", "y");
export const NOMSU_OP = /[#'`~@^&*+=<>?/%!|\\\-\u2200-\u22FF\u2A00-\u2AFF]+/y;
export const NOMSU_NUM = /-?(?:0x[0-9a-fA-F]+(?:_+[0-9a-fA-F]+)*|[0-9]+(?:_+[0-9]+)*(?:\.[0-9]+(?:_+[0-9]+)*)?)/y;
export const NOMSU_ESCAPE = /\\(?:["\\abtnvfr]|[xX][0-9a-fA-F]{2}|[0-9]{1,3})/y;
// "@" and a person's whole username (see identify in server.lua), like "@alice"
export const MENTION = /@([A-Za-z0-9_-]+)(?![A-Za-z0-9_-])/y;

// If `mentions` is a list, the [start, end] of each @name in the code is added to it. If
// `links` is a Map, the words that start at its keys and end at their {stop} link to {rule},
// and to where in it {defined} (as a [start, stop] of byte offsets), if that's known, and
// {action} is where the action they're in is (likewise).
export function highlightNomsu(src, mentions, links) {
  let html = "", i = 0;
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
  // A person, in text or code (see people.js), who shows as their name, except in the
  // editor (which passes `mentions`), where the text has to line up with what's typed
  const person = (re) => {
    if (mentions) return false;
    re.lastIndex = i;
    const m = re.exec(src);
    if (!m) return false;
    html += personHTML(m[1], m[0]);
    i += m[0].length;
    return true;
  };
  // A run of text up to one of `stops`, or a person's cartouche (which is two characters)
  const textRun = (stops) => take("text", Math.max(src.startsWith("𓊆", i) ? 2 : 1, src.slice(i).search(stops)));
  const lineStart = (pos) => src.lastIndexOf("\n", pos - 1) + 1;
  const indentAt = (pos) => { let n = 0; while (src[pos + n] === " ") n++; return n; };
  const eol = (pos) => { const e = src.indexOf("\n", pos); return e < 0 ? src.length : e; };
  // "$name", "$", or "$(...)", which is code inside
  const variable = () => {
    if (src[i + 1] === "(") { take("var", 2); stack.push({mode: "code", close: ")", cls: "var"}); }
    else take("var", 1 + match(NOMSU_WORD, i + 1));
  };
  // After a "\" in text: "\$var", "\(code)", or "\{table}"
  const interpolation = () => {
    const c = src[i + 1];
    if (c === "$") { take("esc", 1); variable(); return true; }
    if (c === "(" || c === "{") {
      take("esc", 2);
      stack.push({mode: "code", close: c === "(" ? ")" : "}", cls: "esc"});
      return true;
    }
    return false;
  };

  if (src.startsWith("#!")) take("comment", eol(0));
  while (i < src.length) {
    const top = stack[stack.length - 1], c = src[i];
    if (top.mode === "text") {
      let n;
      if (c === '"') { take("text", 1); stack.pop(); }
      else if (c === "\n") stack.pop(); // Missing its closing quote
      else if ((n = match(NOMSU_ESCAPE))) take("esc", n);
      else if (c === "\\" && interpolation()) { /* it took the interpolation */ }
      else if (src.startsWith("𓊆", i) && person(PERSON_TEXT)) { /* it took the person */ }
      else textRun(/["\\\n]|𓊆|$/);
    } else if (top.mode === "block text") {
      if (c === "\n") { take(null, 1); continue; }
      if (i === lineStart(i)) {
        const n = indentAt(i), blank = i + n === eol(i);
        if (blank) { take(null, n); continue; }
        if (n === top.indent && src.startsWith('")', i + n)) {
          take(null, n); take("text", 2); stack.pop(); continue;
        } else if (n === top.indent && src.startsWith("....", i + n)) {
          take(null, n); take("esc", 4); continue;
        } else if (n < top.indent + 4) { stack.pop(); continue; } // Missing its closing ")
        take(null, top.indent + 4);
        continue;
      }
      if (src.startsWith("\\\\", i)) take("esc", 2);
      else if (c === "\\" && interpolation()) { /* it took the interpolation */ }
      else if (src.startsWith("𓊆", i) && person(PERSON_TEXT)) { /* it took the person */ }
      else textRun(/[\\\n]|𓊆|$/);
    } else {
      let n;
      if (c === " " || c === "\n" || c === "\t" || c === "\r") take(null, 1);
      else if (src.startsWith("###", i)) {
        // Comments continue onto following lines that are indented further
        const indent = indentAt(lineStart(i));
        let end = eol(i);
        for (let s = end + 1; s < src.length; s = eol(s) + 1) {
          if (s + indentAt(s) === eol(s)) continue; // Blank line
          if (indentAt(s) < indent + 4) break;
          end = eol(s);
        }
        take("comment", end - i);
      }
      else if (src.startsWith("..", i) && !src.slice(lineStart(i), i).trim()) take("punct", 2);
      else if (src.startsWith('("', i) && i + 2 === eol(i)) {
        take("text", 2);
        stack.push({mode: "block text", indent: indentAt(lineStart(i))});
      }
      else if (c === '"') { take("text", 1); stack.push({mode: "text"}); }
      else if (c === "$") variable();
      else if ((/[0-9]/.test(c) || (c === "-" && /[0-9]/.test(src[i + 1] || "")
                && (i === 0 || ";,. \r\n\t({[".includes(src[i - 1])))) && (n = match(NOMSU_NUM)))
        take("num", n);
      else if (c === ".") {
        take("punct", 1);
        if ((n = match(NOMSU_WORD) || match(NOMSU_OP)) && !/[0-9]/.test(src[i])) take("key", n);
      }
      else if (c === "(" && person(PERSON_CODE)) { /* it took the person */ }
      else if (c === "(" || c === "{") { take("punct", 1); stack.push({mode: "code", close: c === "(" ? ")" : "}"}); }
      else if ((c === ")" || c === "}") && top.close === c) { take(top.cls || "punct", 1); stack.pop(); }
      else if (":,)}".includes(c)) take("punct", 1);
      else if (c === "@" && (i === 0 || /[\s(){}[\];:,]/.test(src[i - 1]))
               && (MENTION.lastIndex = i, n = MENTION.exec(src)) && knownNames.has(n[1])) {
        if (mentions) mentions.push([i, i + n[0].length]);
        take("mention", n[0].length);
      }
      else if ((n = match(NOMSU_OP))) take("op", n);
      else if ((n = match(NOMSU_WORD))) take("word", n);
      else take(null, 1);
    }
  }
  return html;
}
