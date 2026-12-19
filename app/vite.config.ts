import react from "@vitejs/plugin-react";
import { defineConfig } from "vite";

export default defineConfig({
  // Relative asset paths: the same build serves from / and from a GitHub Pages project path.
  base: "./",
  plugins: [react()],
  server: { port: 5173, host: "127.0.0.1" },
});
