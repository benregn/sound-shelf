import { compile } from "svelte/compiler";
import { defineConfig } from "vitest/config";

export default defineConfig({
  plugins: [
    {
      enforce: "pre",
      name: "svelte-test-transform",
      transform(code: string, id: string) {
        if (!id.endsWith(".svelte")) {
          return null;
        }
        const output = compile(code, {
          css: "injected",
          filename: id,
          generate: "client",
        });
        return { code: output.js.code, map: output.js.map };
      },
    },
  ],
  resolve: { conditions: ["browser"] },
  test: {
    environment: "jsdom",
    include: ["src/**/*.test.ts"],
    pool: "vmForks",
  },
});
