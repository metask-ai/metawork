import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { RendererErrorBoundary } from "./app/RendererErrorBoundary.tsx";
import App from "./app/App.tsx";
import { installWindowChromeBridge } from "./services/window-chrome.ts";
import { I18nProvider } from "./i18n/provider.tsx";
import "./index.css";

document.addEventListener("contextmenu", (event) => event.preventDefault());

installWindowChromeBridge();

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <RendererErrorBoundary>
      <I18nProvider>
        <App />
      </I18nProvider>
    </RendererErrorBoundary>
  </StrictMode>,
);
