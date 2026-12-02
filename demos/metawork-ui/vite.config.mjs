import { defineConfig } from "vite";
import source from "./ui-source.json" with { type: "json" };
import react from "@vitejs/plugin-react";
import tailwindcss from "@tailwindcss/vite";

export default defineConfig({
  define: {
    __METAWORK_PRODUCT_VERSION__: JSON.stringify(`${source.version} Demo`),
    __NATIVE_SDK_VERSION__: JSON.stringify("local-ui-demo"),
  },
  build: {
    outDir: "dist/client",
  },
  optimizeDeps: {
    include: ["react", "react-dom/client"],
  },
  server: {
    host: "0.0.0.0",
    allowedHosts: ["terminal.local"],
    warmup: {
      clientFiles: ["./src/main.tsx"],
    },
  },
  plugins: [react(), tailwindcss()],
});
