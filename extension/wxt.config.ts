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
    description: "Extract audiobook stream URLs and metadata from helsbib.dk.",
    name: "Bib Grabber",
    permissions: ["activeTab"],
  },
  modules: ["@wxt-dev/module-svelte"],
  srcDir: "src",
});
