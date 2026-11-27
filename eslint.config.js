// Settings for ESLint, which `make check` runs on the page's scripts
import js from "@eslint/js";
import globals from "globals";

export default [
  js.configs.recommended,
  {
    files: ["static/js/**/*.js"],
    languageOptions: {
      sourceType: "module",
      globals: globals.browser,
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
