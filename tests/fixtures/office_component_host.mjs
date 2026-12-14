import { spawn } from "node:child_process";
import { once } from "node:events";
import { createInterface } from "node:readline";

export function componentHost(executable, data, inputDirectory) {
  const child = spawn(
    executable,
    [data, ...(inputDirectory ? [inputDirectory] : [])],
    {
      stdio: ["pipe", "pipe", "inherit"],
    },
  );
  const lines = createInterface({ input: child.stdout })[
    Symbol.asyncIterator
  ]();
  const exit = once(child, "exit");
  return {
    async request(request) {
      child.stdin.write(
        (typeof request === "string" ? request : JSON.stringify(request)) +
          "\n",
      );
      const line = await lines.next();
      if (line.done) throw new Error("Component host exited before replying");
      return JSON.parse(line.value);
    },
    async close() {
      child.stdin.end();
      const [code, signal] = await exit;
      if (code !== 0)
        throw new Error(`Component host exited: ${code ?? signal}`);
    },
  };
}
