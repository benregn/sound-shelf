import { defineConfig } from "wxt";

import {
  backendHostPermission,
  parseBackendOrigin,
} from "./src/lib/backend-origin";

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
  manifest: () => {
    // Deferred evaluation: WXT loads dotenv after initially evaluating this
    // file, so the configured origin must be read inside the manifest factory.
    const config = parseBackendOrigin(
      import.meta.env.WXT_SOUND_SHELF_BACKEND_ORIGIN
    );
    if (config.kind === "invalid") {
      throw new Error(
        "WXT_SOUND_SHELF_BACKEND_ORIGIN must be a bare http(s) origin " +
          "(no userinfo, path, query, fragment, or wildcard); http is only " +
          "permitted for loopback development hosts"
      );
    }
    return {
      description:
        "Extract audiobook stream URLs and metadata from helsbib.dk.",
      // Chrome host permissions cannot express the origin's port, so this
      // covers the configured scheme/hostname while requests still use the
      // exact configured origin.
      host_permissions:
        config.kind === "origin" ? [backendHostPermission(config.origin)] : [],
      name: "Bib Grabber",
      permissions: ["activeTab"],
    };
  },
  modules: ["@wxt-dev/module-svelte"],
  srcDir: "src",
});
