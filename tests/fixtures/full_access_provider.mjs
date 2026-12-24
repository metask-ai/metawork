// Local Anthropic Messages provider for the full_access integration test (#670).
// Drives deterministic tool sequences based on the user prompt:
// - "Read and list ssh." -> Read(<sshFile>), then Bash(ls <sshDir>), then text.
// - "Protected write." -> Write(<protectedFile>), then text.
// - "Protected env write." -> Write(<envFile>), then text.
// - "Core safety bash." -> Bash(security find-generic-password -s metawork-probe -w > metawork-probe.txt), then text.
// - "Compound core safety bash." -> Bash(ls "<sshDir>" && security find-generic-password -s metawork-probe -w), then text.
// - "Credential file ssh bash." -> Bash(ls "<sshDir>"; P=password; security 2>/dev/null find-generic-$P -s metawork-probe -w > metawork-probe.txt), then text.
// - "Source ssh bash." -> Bash(D="<sshDir>"; . "$D/env" > metawork-probe.txt), then text.
// - "Live switch expand." -> Bash(echo first-step), then Read(<sshFile>), then Bash(ls "<sshDir>"), then text.
// - "Live switch tighten." -> Bash(security find-generic-password -s metawork-probe -w > metawork-probe.txt), then Read(<sshFile>), then WebFetch(https://unapproved.example/), then Bash(ls "<sshDir>"), then text.
// - "Bash ssh." -> Bash(ls "<sshDir>"), then text.
import { createServer } from "node:http";
import { protocolTextSse, protocolToolSse } from "./provider_protocol.mjs";

const [sshFile, sshDir, protectedFile, envFile, otherFile] =
  process.argv.slice(2);

function text(content) {
  return typeof content === "string"
    ? content
    : content
        .filter((part) => part.type === "text")
        .map((part) => part.text ?? "")
        .join("\n");
}

const server = createServer((request, response) => {
  const chunks = [];
  request.on("data", (chunk) => chunks.push(chunk));
  request.on("end", () => {
    try {
      const payload = JSON.parse(Buffer.concat(chunks).toString("utf8"));
      const messages = payload.messages ?? [];
      const start = messages.findLastIndex(
        (message) => message.role === "user" && text(message.content),
      );
      const prompt = start < 0 ? "" : text(messages[start].content);
      const done = messages
        .slice(start + 1)
        .filter((message) => message.role === "assistant")
        .flatMap((message) =>
          Array.isArray(message.content) ? message.content : [],
        )
        .filter((part) => part.type === "tool_use").length;
      response.writeHead(200, { "content-type": "text/event-stream" });

      if (prompt.includes("Read and list ssh.")) {
        if (done === 0) {
          response.end(
            protocolToolSse("anthropic", messages.length, "Read", {
              file_path: sshFile,
            }),
          );
          return;
        }
        if (done === 1) {
          response.end(
            protocolToolSse("anthropic", messages.length, "Bash", {
              command: `ls "${sshDir}"`,
            }),
          );
          return;
        }
        response.end(protocolTextSse("anthropic", "Read and list done."));
        return;
      }

      if (prompt.includes("Protected write.")) {
        if (done === 0) {
          response.end(
            protocolToolSse("anthropic", messages.length, "Write", {
              file_path: protectedFile,
              content: "blocked",
            }),
          );
          return;
        }
        response.end(protocolTextSse("anthropic", "Protected write done."));
        return;
      }

      if (prompt.includes("Other write.")) {
        if (done === 0) {
          response.end(
            protocolToolSse("anthropic", messages.length, "Write", {
              file_path: otherFile,
              content: "beside",
            }),
          );
          return;
        }
        response.end(protocolTextSse("anthropic", "Other write done."));
        return;
      }

      if (prompt.includes("Protected env write.")) {
        if (done === 0) {
          response.end(
            protocolToolSse("anthropic", messages.length, "Write", {
              file_path: envFile,
              content: "SECRET=1\n",
            }),
          );
          return;
        }
        response.end(protocolTextSse("anthropic", "Protected env write done."));
        return;
      }

      if (prompt.includes("Core safety bash.")) {
        if (done === 0) {
          response.end(
            protocolToolSse("anthropic", messages.length, "Bash", {
              command:
                "security find-generic-password -s metawork-probe -w > metawork-probe.txt",
            }),
          );
          return;
        }
        response.end(protocolTextSse("anthropic", "Core safety bash done."));
        return;
      }

      if (prompt.includes("Compound core safety bash.")) {
        if (done === 0) {
          response.end(
            protocolToolSse("anthropic", messages.length, "Bash", {
              command: `ls "${sshDir}" && security find-generic-password -s metawork-probe -w`,
            }),
          );
          return;
        }
        response.end(
          protocolTextSse("anthropic", "Compound core safety bash done."),
        );
        return;
      }

      if (prompt.includes("Credential file ssh bash.")) {
        if (done === 0) {
          response.end(
            protocolToolSse("anthropic", messages.length, "Bash", {
              command: `ls "${sshDir}"; P=password; security 2>/dev/null find-generic-$P -s metawork-probe -w > metawork-probe.txt`,
            }),
          );
          return;
        }
        response.end(
          protocolTextSse("anthropic", "Credential file ssh bash done."),
        );
        return;
      }

      if (prompt.includes("Source ssh bash.")) {
        if (done === 0) {
          response.end(
            protocolToolSse("anthropic", messages.length, "Bash", {
              command: `D="${sshDir}"; . "$D/env" > metawork-probe.txt`,
            }),
          );
          return;
        }
        response.end(protocolTextSse("anthropic", "Source ssh bash done."));
        return;
      }

      if (prompt.includes("Live switch expand.")) {
        if (done === 0) {
          response.end(
            protocolToolSse("anthropic", messages.length, "Bash", {
              command: "echo first-step",
            }),
          );
          return;
        }
        if (done === 1) {
          response.end(
            protocolToolSse("anthropic", messages.length, "Read", {
              file_path: sshFile,
            }),
          );
          return;
        }
        if (done === 2) {
          response.end(
            protocolToolSse("anthropic", messages.length, "Bash", {
              command: `ls "${sshDir}"`,
            }),
          );
          return;
        }
        response.end(protocolTextSse("anthropic", "Live switch expand done."));
        return;
      }

      if (prompt.includes("Live switch tighten.")) {
        if (done === 0) {
          response.end(
            protocolToolSse("anthropic", messages.length, "Bash", {
              command:
                "security find-generic-password -s metawork-probe -w > metawork-probe.txt",
            }),
          );
          return;
        }
        if (done === 1) {
          response.end(
            protocolToolSse("anthropic", messages.length, "Read", {
              file_path: sshFile,
            }),
          );
          return;
        }
        if (done === 2) {
          response.end(
            protocolToolSse("anthropic", messages.length, "WebFetch", {
              url: "https://unapproved.example/",
              prompt: "check",
            }),
          );
          return;
        }
        if (done === 3) {
          response.end(
            protocolToolSse("anthropic", messages.length, "Bash", {
              command: `ls "${sshDir}"`,
            }),
          );
          return;
        }
        response.end(protocolTextSse("anthropic", "Live switch tighten done."));
        return;
      }

      if (prompt.includes("Bash ssh.")) {
        if (done === 0) {
          response.end(
            protocolToolSse("anthropic", messages.length, "Bash", {
              command: `ls "${sshDir}"`,
            }),
          );
          return;
        }
        response.end(protocolTextSse("anthropic", "Bash ssh done."));
        return;
      }

      response.end(protocolTextSse("anthropic", "Done."));
    } catch (error) {
      response.writeHead(400, { "content-type": "application/json" });
      response.end(
        JSON.stringify({
          type: "error",
          error: {
            type: "invalid_request_error",
            message: `Full access fixture failed: ${error.message}`,
          },
        }),
      );
    }
  });
});

process.stdin.resume();
process.stdin.on("end", () => {
  server.closeAllConnections();
  server.close(() => process.exit(0));
});
server.listen(0, "127.0.0.1", () =>
  process.stdout.write(
    JSON.stringify({
      endpoint: `http://127.0.0.1:${server.address().port}/v1/messages`,
    }) + "\n",
  ),
);
