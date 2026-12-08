// Settings for ESLint, which `make check` runs on the page's scripts
import js from "@eslint/js";

// The browser globals that the page's scripts use. A script that uses another one needs it
// added here.
const browserGlobals = Object.fromEntries([
  "AbortController", "CSS", "DOMParser", "Highlight", "Node", "NodeFilter", "ResizeObserver", "TextDecoderStream",
  "URLSearchParams", "WebSocket", "clearInterval", "clearTimeout", "confirm", "document", "fetch",
  "history", "localStorage", "location", "matchMedia", "prompt", "setInterval", "setTimeout",
  "window",
].map(name => [name, "readonly"]));

export default [
  js.configs.recommended,
  {
    files: ["static/js/**/*.js"],
    languageOptions: {
      sourceType: "module",
      globals: browserGlobals,
    },
    rules: {
      // The page uses empty catch blocks for errors that the page can ignore. For example,
      // the page works without localStorage.
      "no-empty": ["error", {allowEmptyCatch: true}],
    },
  },
  {
    // The script that picks the theme runs before the page first shows, so it isn't a
    // module (see static/js/theme.js)
    files: ["static/js/theme.js"],
    languageOptions: {sourceType: "script"},
  },
];
