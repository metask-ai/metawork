// The Bridge as the interface sees it, whose other end is the test that
// started this process. Nothing asked or answered is made up here.
//
// A line to the test is `invoke <id> <command> <payload>`, `pass` for one pass
// of the application, `done <report>` or `failed <report>`. A line from it is
// `reply <response>` or `event <name> <detail>`.
import { createInterface } from "node:readline";

export function hostBridge() {
  const say = (line) => process.stdout.write(`${line}\n`);
  // Whatever else is printed is not for the test to read.
  for (const name of ["log", "info", "debug"])
    console[name] = (...values) => console.error(...values);
  const waiting = new Map();
  const listeners = new Map();
  /** Every request about a Task, with its reply. */
  const exchanged = [];
  let requests = 0;
  createInterface({ input: process.stdin }).on("line", (line) => {
    const [, kind, rest] = line.match(/^(\w+) (.*)$/s);
    if (kind === "event") {
      const [, name, detail] = rest.match(/^(\S+) (.*)$/s);
      for (const consume of listeners.get(name) ?? [])
        consume(JSON.parse(detail));
      return;
    }
    const { id, ok, result, error } = JSON.parse(rest);
    const { record, resolve, reject } = waiting.get(id);
    waiting.delete(id);
    record.reply = ok ? result : error;
    if (ok) resolve(result);
    else reject(new Error(`${record.command}: ${error.message}`));
  });
  const passes = setInterval(() => say("pass"), 10);
  return {
    exchanged,
    bridge: {
      invoke(command, payload) {
        const id = String(++requests);
        const record = { command, payload, reply: null };
        if (command.startsWith("metawork.tasks.")) exchanged.push(record);
        return new Promise((resolve, reject) => {
          waiting.set(id, { record, resolve, reject });
          say(`invoke ${id} ${command} ${JSON.stringify(payload ?? null)}`);
        });
      },
      on(name, consume) {
        const consumers = listeners.get(name) ?? new Set();
        listeners.set(name, consumers.add(consume));
        return () => consumers.delete(consume);
      },
    },
    finish(ended, report) {
      clearInterval(passes);
      process.stdout.write(
        `${ended ? "done" : "failed"} ${JSON.stringify({ exchanged, ...report })}\n`,
        () => process.exit(0),
      );
    },
  };
}
