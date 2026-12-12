import { Component, type ReactNode } from "react";
import { reportRendererError } from "../services/renderer-errors.ts";

export class RendererErrorBoundary extends Component<{ children: ReactNode }> {
  state = { failed: false };

  static getDerivedStateFromError() {
    return { failed: true };
  }

  componentDidCatch(error: unknown) {
    reportRendererError("render", error);
  }

  render() {
    return this.state.failed ? null : this.props.children;
  }
}
