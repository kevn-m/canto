import { readFileSync } from "node:fs";
import { defineConfig } from "vitest/config";

// Mirrors wrangler's "Data" rule so src/index.ts's .cer imports load in tests.
export default defineConfig({
  plugins: [
    {
      name: "stub-cloudflare-workers",
      enforce: "pre",
      resolveId: (id) => (id === "cloudflare:workers" ? "\0cloudflare-workers" : null),
      load: (id) =>
        id === "\0cloudflare-workers"
          ? "export class DurableObject { constructor(ctx, env) { this.ctx = ctx; this.env = env; } }"
          : null,
    },
    {
      name: "cer-as-arraybuffer",
      load(id) {
        if (!id.endsWith(".cer")) return null;
        const base64 = readFileSync(id).toString("base64");
        return `const bytes = Uint8Array.from(atob("${base64}"), (c) => c.charCodeAt(0));
export default bytes.buffer;`;
      },
    },
  ],
});
