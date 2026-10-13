import { defineConfig } from "wxt";

// See https://wxt.dev/api/config.html
export default defineConfig({
  hooks: {
    "entrypoints:found": (_wxt, entrypoints) => {
      entrypoints.splice(
        0,
        entrypoints.length,
        ...entrypoints.filter(
          ({ inputPath }) => !inputPath.endsWith(".test.ts")
        )
      );
    },
  },
  manifest: {
    permissions: ["activeTab"],
  },
  modules: ["@wxt-dev/module-svelte"],
  srcDir: "src",
});
