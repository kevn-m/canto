import { readFileSync } from "node:fs";
import { defineConfig } from "vitest/config";

// Mirrors wrangler's "Data" rule so src/index.ts's .cer imports load in tests.
export default defineConfig({
  plugins: [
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
