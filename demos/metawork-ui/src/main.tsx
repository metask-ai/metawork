import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import App from "@renderer/app/App.tsx";
import { I18nProvider } from "@renderer/i18n/provider.tsx";
import { DemoWorkspacePicker } from "./demo/WorkspacePicker.tsx";
import "@renderer/index.css";
import "./demo/visual.css";

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <I18nProvider>
      <App />
      <DemoWorkspacePicker />
    </I18nProvider>
  </StrictMode>,
);
