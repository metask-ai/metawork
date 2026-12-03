import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";
import tailwindcss from "@tailwindcss/vite";
import { fileURLToPath } from "node:url";
import path from "node:path";
import productPackage from "../../package.json" with { type: "json" };
import packageJson from "./package.json" with { type: "json" };

const root = fileURLToPath(new URL(".", import.meta.url));
const renderer = path.resolve(root, "../../frontend/src");

export default defineConfig({
  define: {
    __METAWORK_PRODUCT_VERSION__: JSON.stringify(
      `${productPackage.version} Demo`,
    ),
    __NATIVE_SDK_VERSION__: JSON.stringify("local-ui-demo"),
  },
  resolve: {
    alias: { "@renderer": renderer },
    dedupe: [...Object.keys(packageJson.dependencies), "tailwindcss"],
  },
  build: { outDir: "dist/client" },
  optimizeDeps: { include: ["react", "react-dom/client"] },
  server: {
    host: "127.0.0.1",
    warmup: { clientFiles: ["./src/main.tsx"] },
  },
  plugins: [
    {
      name: "metawork-demo-platform",
      enforce: "pre",
      transform(code, id) {
        if (id.split("?")[0] === path.join(renderer, "index.css"))
          return `${code}\n@source "${renderer}";\n`;
        return null;
      },
      resolveId(id, importer) {
        if (importer?.split("?")[0] !== path.join(renderer, "app/App.tsx"))
          return null;
        if (id === "../bridge/client.ts")
          return path.join(root, "src/demo/client.ts");
        return null;
      },
    },
    react(),
    tailwindcss(),
  ],
});
