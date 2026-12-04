import { defineConfig, loadEnv } from "vite";
import react from "@vitejs/plugin-react";

// 开发期把后端 API 反代到 8000，避免 CORS。生产部署时前端可与后端同源，
// 或把 /v1 指到真实后端地址。
export default defineConfig(({ mode }) => {
  const env = loadEnv(mode, ".", "AGENTGATE_");
  const apiTarget = env.AGENTGATE_API_URL || "http://localhost:8000";
  return {
    plugins: [react()],
    server: {
      port: 3000,
      proxy: {
        "/v1": {
          target: apiTarget,
          changeOrigin: true,
        },
        "/healthz": apiTarget,
        "/readyz": apiTarget,
      },
    },
  };
});
