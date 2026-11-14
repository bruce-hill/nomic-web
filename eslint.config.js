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
      // Like when localStorage can't be used, which the page does without
      "no-empty": ["error", {allowEmptyCatch: true}],
    },
  },
];
