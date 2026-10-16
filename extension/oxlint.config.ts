import { defineConfig } from "oxlint";
import antiSlop from "ultracite/oxlint/anti-slop";
import core from "ultracite/oxlint/core";
import svelte from "ultracite/oxlint/svelte";

export default defineConfig({
  extends: [core, svelte, antiSlop],
  ignorePatterns: core.ignorePatterns,
  options: { typeAware: true },
  overrides: [
    {
      files: ["**/*.svelte"],
      rules: {
        "unicorn/filename-case": ["error", { case: "pascalCase" }],
      },
    },
  ],
});
