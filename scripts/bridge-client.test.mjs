import assert from "node:assert/strict";
import test from "node:test";
import { readFileSync } from "node:fs";

import {
  BridgeClient,
  BridgeCommandTimeoutError,
  RendererBridgeContractError,
} from "../frontend/src/services/client.ts";
import { declareImageInput } from "../frontend/src/features/models/model-declaration.ts";
import { FilePreviewLoader } from "../frontend/src/services/file-preview.ts";
import { TaskDetailContractError } from "../frontend/src/contracts/contract-error.ts";

function bridgeWith(invoke) {
  return {
    invoke,
    on() {
      return () => undefined;
    },
  };
}

test("notification navigation decodes an exact connection-scoped Task identity", () => {
  let consume;
  let removed = false;
  const client = new BridgeClient({
    bridge: {
      invoke: async () => {},
      on(name, callback) {
        assert.equal(name, "metawork:open-task");
        consume = callback;
        return () => {
          removed = true;
        };
      },
    },
  });
  const seen = [];
  const errors = [];
  const unsubscribe = client.onTaskOpen(
    (target) => seen.push(target),
    (error) => errors.push(error),
  );
  consume(
    JSON.parse(
      readFileSync(
        new URL(
          "../frontend/src/contracts/__fixtures__/task-open.fixture",
          import.meta.url,
        ),
        "utf8",
      ),
    ),
  );
  assert.deepEqual(seen, [{ generation: "1", taskId: "1" }]);
  for (const invalid of [
    { generation: "0", taskId: "1" },
    { generation: "1", taskId: "01" },
    { generation: "1", taskId: "0" },
    { generation: "1", taskId: "1", run: true },
  ])
    consume(invalid);
  assert.equal(errors.length, 4);
  assert.equal(seen.length, 1);
  unsubscribe();
  assert.equal(removed, true);
});

test("Renderer Bridge connect negotiates the exact contract before returning a generation", async () => {
  const calls = [];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return {
        accepted: true,
        contractId: "metawork.renderer-bridge",
        contractRevision: 1,
        generation: "3",
        error: null,
        attachmentInput: { mode: "native_paths", maxChunkBytes: "131072" },
      };
    }),
  });

  assert.equal(await client.connect(), "3");
  assert.deepEqual(calls, [
    {
      command: "metawork.events.connect",
      payload: {
        contractId: "metawork.renderer-bridge",
        contractRevision: 1,
      },
    },
  ]);
});

test("Renderer Bridge mismatch and malformed acceptance are terminal contract failures", async () => {
  for (const [response, code] of [
    [
      {
        accepted: false,
        contractId: "metawork.renderer-bridge",
        contractRevision: 1,
        generation: null,
        error: "revision_mismatch",
      },
      "revision_mismatch",
    ],
    [
      {
        accepted: true,
        contractId: "other.renderer-bridge",
        contractRevision: 1,
        generation: "1",
        error: null,
      },
      "invalid_response",
    ],
  ]) {
    const client = new BridgeClient({
      bridge: bridgeWith(async () => response),
    });
    await assert.rejects(
      client.connect(),
      (error) =>
        error instanceof RendererBridgeContractError && error.code === code,
    );
  }
});

test("Account summary refresh uses the exact empty revision-one command", async () => {
  const calls = [];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return { accepted: true, errorCode: "none", attemptId: "19" };
    }),
  });
  assert.deepEqual(await client.account.refreshSummary(), {
    accepted: true,
    errorCode: "none",
    attemptId: "19",
  });
  assert.deepEqual(calls, [
    { command: "metawork.account.refreshSummary", payload: {} },
  ]);
});

test("Account recharge opens through one fixed empty-payload command", async () => {
  const calls = [];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return { accepted: true, errorCode: "none", attemptId: null };
    }),
  });
  assert.deepEqual(await client.account.openRecharge(), {
    accepted: true,
    errorCode: "none",
    attemptId: null,
  });
  assert.deepEqual(calls, [
    { command: "metawork.account.openRecharge", payload: {} },
  ]);
});

test("The Metask account page opens through one fixed empty-payload command", async () => {
  const calls = [];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return { accepted: true, errorCode: "none", attemptId: null };
    }),
  });
  assert.deepEqual(await client.account.openAccountPage(), {
    accepted: true,
    errorCode: "none",
    attemptId: null,
  });
  assert.deepEqual(calls, [
    { command: "metawork.account.openAccountPage", payload: {} },
  ]);
});

test("The Metask membership page opens through one fixed empty-payload command", async () => {
  const calls = [];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return { accepted: true, errorCode: "none", attemptId: null };
    }),
  });
  assert.deepEqual(await client.account.openMembership(), {
    accepted: true,
    errorCode: "none",
    attemptId: null,
  });
  assert.deepEqual(calls, [
    { command: "metawork.account.openMembership", payload: {} },
  ]);
});

test("External links use one typed Host command and decode its closed outcome set", async () => {
  const calls = [];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return { outcome: "opened" };
    }),
  });

  assert.deepEqual(await client.openExternalLink("https://example.com/a?q=1"), {
    outcome: "opened",
  });
  assert.deepEqual(calls, [
    {
      command: "metawork.host.links.openExternal",
      payload: { url: "https://example.com/a?q=1" },
    },
  ]);
});

test("External link outcomes fail closed when the Host changes shape", async () => {
  const client = new BridgeClient({
    bridge: bridgeWith(async () => ({ outcome: "maybe" })),
  });
  await assert.rejects(client.openExternalLink("https://example.com"));
});

test("Product store recovery uses revision-bound typed commands", async () => {
  const calls = [];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return { outcome: "recovered" };
    }),
  });

  assert.deepEqual(await client.tasks.recoverHistory("17"), {
    outcome: "recovered",
  });
  assert.deepEqual(await client.scheduledTasks.recoverStore("18"), {
    outcome: "recovered",
  });
  assert.deepEqual(calls, [
    {
      command: "metawork.tasks.recoverHistory",
      payload: { expectedRevision: "17" },
    },
    {
      command: "metawork.scheduledTasks.recoverStore",
      payload: { expectedRevision: "18" },
    },
  ]);
});

test("Task completion acknowledgement preserves exact Task and Run identity", async () => {
  const calls = [];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return { taskId: "11", runId: "17", marked: true };
    }),
  });

  assert.deepEqual(await client.tasks.markCompletionSeen("11", "17"), {
    taskId: "11",
    runId: "17",
    marked: true,
  });
  assert.deepEqual(calls, [
    {
      command: "metawork.tasks.markCompletionSeen",
      payload: { taskId: "11", runId: "17" },
    },
  ]);

  const mismatched = new BridgeClient({
    bridge: bridgeWith(async () => ({
      taskId: "11",
      runId: "18",
      marked: false,
    })),
  });
  await assert.rejects(mismatched.tasks.markCompletionSeen("11", "17"));
});

test("attachment release carries only its opaque grant", async () => {
  const calls = [];
  const token = "a".repeat(48);
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return { released: true };
    }),
  });
  assert.deepEqual(await client.attachments.release(token), { released: true });
  assert.deepEqual(calls, [
    { command: "metawork.attachments.release", payload: { token } },
  ]);
});

test("Task model selection carries source-qualified authority", async () => {
  const calls = [];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return {
        accepted: true,
        taskId: "11",
        selectionRevision: "18",
        reason: null,
      };
    }),
  });

  assert.deepEqual(
    await client.tasks.selectModel(
      "11",
      "17",
      { sourceId: "metask", modelId: "model-2" },
      "19",
      "23",
    ),
    { accepted: true, taskId: "11", selectionRevision: "18", reason: null },
  );
  assert.deepEqual(calls, [
    {
      command: "metawork.tasks.selectModel",
      payload: {
        taskId: "11",
        expectedSelectionRevision: "17",
        targetModelRef: {
          sourceId: "metask",
          modelId: "model-2",
        },
        expectedSourceGeneration: "19",
        expectedCatalogGeneration: "23",
      },
    },
  ]);
});

/** The receipt the Host answers a provider create with, as Bridge writes it. */
const providerCreateReceipt = JSON.parse(
  readFileSync(
    new URL("../src/bridge/provider_create.fixture", import.meta.url),
    "utf8",
  ),
);

test("Provider creation can carry its first model without a second command", async () => {
  const calls = [];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return providerCreateReceipt;
    }),
  });
  const vision = {
    id: "custom-model",
    metadata: declareImageInput(undefined, true),
  };
  await client.models.createCustomProvider({
    displayName: "Custom",
    protocol: "openai_responses",
    normalizedBaseUrl: "https://example.com/responses",
    apiKey: "fixture-secret",
    model: vision,
  });
  const created = await client.models.createBuiltinProvider({
    providerId: "deepseek",
    baseUrl: "https://api.deepseek.com",
    apiKey: "fixture-secret",
    model: { id: "deepseek-flash" },
  });
  // The receipt names the committed source and the epoch the Host answered in.
  assert.deepEqual(created.provider, {
    id: "custom-provider-0123456789abcdef0123456789abcdef",
    providerRevision: "7",
    sourceGeneration: "11",
    catalogGeneration: "13",
  });
  assert.equal(created.securityEpoch, "2");
  assert.equal(calls.length, 2);
  // The first model's declaration travels with the create, as Host reads it.
  assert.deepEqual(calls[0].payload.model, structuredClone(vision));
  assert.equal(calls[0].payload.model.metadata.capabilities.imageInput, true);
  assert.deepEqual(calls[1].payload.model, { id: "deepseek-flash" });
  assert.equal(calls[0].command, "metawork.models.customProviders.create");
  assert.equal(calls[1].command, "metawork.models.builtinProviders.create");
});

test("Custom Provider and model commands carry split source-qualified revisions", async () => {
  const calls = [];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return command.endsWith("Providers.create")
        ? providerCreateReceipt
        : { accepted: true, errorCode: "none", attemptId: null };
    }),
  });

  await client.models.createCustomProvider({
    displayName: "Provider",
    protocol: "openai_responses",
    normalizedBaseUrl: "https://api.example.com/v1/responses",
    apiKey: "create-secret",
  });
  await client.models.createBuiltinProvider({
    providerId: "deepseek",
    baseUrl: "https://api.deepseek.com",
    apiKey: "builtin-secret",
  });
  await client.models.updateBuiltinProviderBaseUrl({
    providerId: "source-2",
    expectedProviderRevision: "29",
    baseUrl: "https://gateway.example.com/deepseek/v1",
  });
  await client.models.updateCustomProvider({
    providerId: "source-1",
    expectedProviderRevision: "2",
    displayName: "Provider 2",
    protocol: "openai_responses",
    normalizedBaseUrl: "https://api.example.com/v1/responses",
  });
  await client.models.replaceCustomProviderCredential(
    "source-1",
    "3",
    "replacement-secret",
  );
  await client.models.testCustomModel("source-1", "3", "model-a", "5", "7");
  await client.models.addCustomModel({
    providerId: "source-1",
    expectedProviderRevision: "3",
    expectedCatalogGeneration: "7",
    model: { id: "model-b" },
  });
  await client.models.replaceCustomModel({
    selection: { sourceId: "source-1", modelId: "model-b" },
    expectedProviderRevision: "11",
    expectedCatalogGeneration: "13",
    replacement: { id: "model-c" },
  });
  await client.models.removeCustomModel({
    selection: { sourceId: "source-1", modelId: "model-c" },
    expectedProviderRevision: "17",
    expectedCatalogGeneration: "19",
  });
  await client.models.removeCustomProvider("source-1", "23");

  assert.deepEqual(calls, [
    {
      command: "metawork.models.customProviders.create",
      payload: {
        displayName: "Provider",
        protocol: "openai_responses",
        normalizedBaseUrl: "https://api.example.com/v1/responses",
        apiKey: "create-secret",
      },
    },
    {
      command: "metawork.models.builtinProviders.create",
      payload: {
        providerId: "deepseek",
        baseUrl: "https://api.deepseek.com",
        apiKey: "builtin-secret",
      },
    },
    {
      command: "metawork.models.builtinProviders.updateBaseUrl",
      payload: {
        providerId: "source-2",
        expectedProviderRevision: "29",
        baseUrl: "https://gateway.example.com/deepseek/v1",
      },
    },
    {
      command: "metawork.models.customProviders.update",
      payload: {
        providerId: "source-1",
        expectedProviderRevision: "2",
        displayName: "Provider 2",
        protocol: "openai_responses",
        normalizedBaseUrl: "https://api.example.com/v1/responses",
      },
    },
    {
      command: "metawork.models.customProviders.replaceCredential",
      payload: {
        providerId: "source-1",
        expectedProviderRevision: "3",
        apiKey: "replacement-secret",
      },
    },
    {
      command: "metawork.models.customModels.test",
      payload: {
        model: { sourceId: "source-1", modelId: "model-a" },
        expectedProviderRevision: "3",
        expectedSourceGeneration: "5",
        expectedCatalogGeneration: "7",
      },
    },
    {
      command: "metawork.models.customModels.add",
      payload: {
        providerId: "source-1",
        expectedProviderRevision: "3",
        expectedCatalogGeneration: "7",
        model: { id: "model-b" },
      },
    },
    {
      command: "metawork.models.customModels.replace",
      payload: {
        selection: { sourceId: "source-1", modelId: "model-b" },
        expectedProviderRevision: "11",
        expectedCatalogGeneration: "13",
        replacement: { id: "model-c" },
      },
    },
    {
      command: "metawork.models.customModels.remove",
      payload: {
        selection: { sourceId: "source-1", modelId: "model-c" },
        expectedProviderRevision: "17",
        expectedCatalogGeneration: "19",
      },
    },
    {
      command: "metawork.models.customProviders.remove",
      payload: { providerId: "source-1", expectedProviderRevision: "23" },
    },
  ]);
});

test("native shortcut events stay behind the Bridge client boundary", () => {
  let listener = null;
  let removed = false;
  const client = new BridgeClient({
    bridge: {
      async invoke() {
        return null;
      },
      on(name, consume) {
        assert.equal(name, "shortcut");
        listener = consume;
        return () => {
          removed = true;
        };
      },
    },
  });
  const received = [];

  const unsubscribe = client.onShortcut((shortcut) => received.push(shortcut));
  listener({ id: "settings.open" });
  unsubscribe();

  assert.deepEqual(received, [{ id: "settings.open" }]);
  assert.equal(removed, true);
});

test("native file drops stay behind the Bridge client boundary", async () => {
  let listener = null;
  const client = new BridgeClient({
    bridge: {
      async invoke() {
        return {
          accepted: true,
          contractId: "metawork.renderer-bridge",
          contractRevision: 1,
          generation: "3",
          error: null,
          attachmentInput: { mode: "native_paths", maxChunkBytes: "131072" },
        };
      },
      on(name, consume) {
        assert.equal(name, "drop:files");
        listener = consume;
        return () => undefined;
      },
    },
  });
  const received = [];
  await client.connect();
  client.onFileDrop((paths) => received.push(paths));
  listener({ windowId: 1, paths: ["C:\\work\\notes.txt"] });
  assert.deepEqual(received, [["C:\\work\\notes.txt"]]);
});

test("a wedged mutation times out once and is never replayed by the Bridge client", async () => {
  let calls = 0;
  const client = new BridgeClient({
    bridge: bridgeWith(() => {
      calls += 1;
      return new Promise(() => undefined);
    }),
    commandTimeoutMs: 10,
  });

  await assert.rejects(
    client.account.beginLogin(),
    (error) =>
      error instanceof BridgeCommandTimeoutError &&
      error.command === "metawork.account.beginLogin",
  );
  assert.equal(calls, 1);
});

test("Account refresh retry uses one explicit empty-payload command", async () => {
  const calls = [];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return { accepted: true, errorCode: "none", attemptId: null };
    }),
  });

  assert.deepEqual(await client.account.retryRefresh(), {
    accepted: true,
    errorCode: "none",
    attemptId: null,
  });
  assert.deepEqual(calls, [
    { command: "metawork.account.retryRefresh", payload: {} },
  ]);
});

test("a native Workspace picker remains user-controlled instead of command-timed", async () => {
  const client = new BridgeClient({
    bridge: bridgeWith(
      () =>
        new Promise((resolve) =>
          setTimeout(() => resolve({ selected: false }), 25),
        ),
    ),
    commandTimeoutMs: 5,
  });

  assert.deepEqual(await client.workspaces.choose(), { selected: false });
});

test("a Task's model and effort are waited for longer than a command, as the Host may keep them", async () => {
  const kimi = { sourceId: "metask", modelId: "kimi-k3.1-pro" };
  const client = new BridgeClient({
    bridge: bridgeWith(
      (command) =>
        new Promise((resolve) =>
          setTimeout(
            () =>
              resolve(
                command === "metawork.tasks.selectModel"
                  ? {
                      accepted: true,
                      taskId: "11",
                      selectionRevision: "2",
                      reason: null,
                    }
                  : { accepted: false, taskId: "11", reason: "history_busy" },
              ),
            25,
          ),
        ),
    ),
    commandTimeoutMs: 5,
  });
  assert.equal(
    (await client.tasks.selectModel("11", "1", kimi, "3", "4")).accepted,
    true,
  );
  assert.equal(
    (await client.tasks.setReasoningEffort("11", kimi, "low")).reason,
    "history_busy",
  );
  await assert.rejects(
    client.tasks.compact("11", "1"),
    BridgeCommandTimeoutError,
  );
});

test("MCP native approval remains user-controlled instead of command-timed", async () => {
  const client = new BridgeClient({
    bridge: bridgeWith(
      () =>
        new Promise((resolve) =>
          setTimeout(
            () => resolve({ outcome: "cancelled", desiredGeneration: null }),
            25,
          ),
        ),
    ),
    commandTimeoutMs: 5,
  });
  assert.deepEqual(await client.mcp.approveConnection("7", "server-1"), {
    outcome: "cancelled",
    desiredGeneration: null,
  });
});

test("product BridgeClient exposes no native window actions or state", () => {
  const client = new BridgeClient({
    bridge: bridgeWith(async () => null),
  });
  for (const method of [
    "beginWindowDrag",
    "controlWindow",
    "openWindowSystemMenu",
    "windowState",
  ])
    assert.equal(client[method], undefined);
});

test("MCP management uses only typed revision 1 commands", async () => {
  const calls = [];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      if (command === "metawork.mcp.applyConfiguration")
        return { outcome: "started" };
      if (command === "metawork.mcp.refreshCatalog")
        return { outcome: "started" };
      if (command === "metawork.mcp.testConnection")
        return { outcome: "started" };
      if (command === "metawork.mcp.probeHttpDraft")
        return {
          outcome: "redirected",
          endpoint: "https://mcp.example.test/connect",
        };
      if (command === "metawork.mcp.verifyAndAddHttpDraft")
        return { outcome: "failed" };
      if (command === "metawork.mcp.authorizeOAuth")
        return { outcome: "started", operationId: "oauth-op" };
      if (command === "metawork.mcp.cancelAuthorization")
        return { outcome: "cancelled" };
      if (
        command === "metawork.mcp.createStdioServer" ||
        command === "metawork.mcp.createHttpServer"
      )
        return {
          outcome: "saved",
          desiredGeneration: "8",
          serverId: "server-1",
        };
      return { outcome: "saved", desiredGeneration: "8" };
    }),
  });

  const http = {
    displayName: "Search",
    negotiation: "automatic",
    timeoutMs: 30000,
    endpoint: "https://mcp.example.test",
    authMode: "oauth",
    headerNames: [],
    registration: { kind: "automatic" },
  };
  await client.mcp.createStdioServer("7", {
    displayName: "Files",
    negotiation: "modern_only",
    timeoutMs: 5000,
    command: "mcp-files",
    arguments: ["--safe"],
    cwd: null,
    environmentNames: ["TOKEN"],
  });
  assert.deepEqual(
    await client.mcp.probeHttpDraft("7", http.displayName, http.endpoint),
    { outcome: "redirected", endpoint: "https://mcp.example.test/connect" },
  );
  const headers = [{ name: "Authorization", value: "Bearer fixture-draft" }];
  assert.deepEqual(
    await client.mcp.verifyAndAddHttpDraft(
      "7",
      http.displayName,
      http.endpoint,
      headers,
    ),
    { outcome: "failed" },
  );
  await client.mcp.createHttpServer("7", http);
  await client.mcp.updateHttpConnection("7", "server-1", http);
  await client.mcp.renameServer("7", "server-1", "Search API");
  await client.mcp.approveConnection("7", "server-1");
  await client.mcp.captureSecret(
    "7",
    "server-1",
    {
      kind: "oauth_client_secret",
    },
    "fixture-client-secret",
  );
  await client.mcp.authorizeOAuth("7", "server-1");
  await client.mcp.cancelAuthorization("oauth-op");
  await client.mcp.setServerEnabled("7", "server-1", true);
  await client.mcp.setAllowedTools("7", "server-1", ["search", "fetch"]);
  await client.mcp.removeServer("7", "server-1");
  await client.mcp.testConnection("7", "server-1");
  await client.mcp.applyConfiguration();
  await client.mcp.applyConfiguration("server-1");
  await client.mcp.refreshCatalog();

  assert.deepEqual(calls, [
    {
      command: "metawork.mcp.createStdioServer",
      payload: {
        expectedDesiredGeneration: "7",
        displayName: "Files",
        negotiation: "modern_only",
        timeoutMs: 5000,
        command: "mcp-files",
        arguments: ["--safe"],
        cwd: null,
        environmentNames: ["TOKEN"],
      },
    },
    {
      command: "metawork.mcp.probeHttpDraft",
      payload: {
        expectedDesiredGeneration: "7",
        displayName: http.displayName,
        endpoint: http.endpoint,
      },
    },
    {
      command: "metawork.mcp.verifyAndAddHttpDraft",
      payload: {
        expectedDesiredGeneration: "7",
        displayName: http.displayName,
        endpoint: http.endpoint,
        headers,
      },
    },
    {
      command: "metawork.mcp.createHttpServer",
      payload: {
        expectedDesiredGeneration: "7",
        ...http,
      },
    },
    {
      command: "metawork.mcp.updateHttpConnection",
      payload: {
        expectedDesiredGeneration: "7",
        serverId: "server-1",
        ...http,
      },
    },
    {
      command: "metawork.mcp.renameServer",
      payload: {
        expectedDesiredGeneration: "7",
        serverId: "server-1",
        displayName: "Search API",
      },
    },
    {
      command: "metawork.mcp.approveConnection",
      payload: { expectedDesiredGeneration: "7", serverId: "server-1" },
    },
    {
      command: "metawork.mcp.captureSecret",
      payload: {
        expectedDesiredGeneration: "7",
        serverId: "server-1",
        slot: { kind: "oauth_client_secret" },
        secret: "fixture-client-secret",
      },
    },
    {
      command: "metawork.mcp.authorizeOAuth",
      payload: { expectedDesiredGeneration: "7", serverId: "server-1" },
    },
    {
      command: "metawork.mcp.cancelAuthorization",
      payload: { operationId: "oauth-op" },
    },
    {
      command: "metawork.mcp.setServerEnabled",
      payload: {
        expectedDesiredGeneration: "7",
        serverId: "server-1",
        enabled: true,
      },
    },
    {
      command: "metawork.mcp.setAllowedTools",
      payload: {
        expectedDesiredGeneration: "7",
        serverId: "server-1",
        toolNames: ["search", "fetch"],
      },
    },
    {
      command: "metawork.mcp.removeServer",
      payload: { expectedDesiredGeneration: "7", serverId: "server-1" },
    },
    {
      command: "metawork.mcp.testConnection",
      payload: { expectedDesiredGeneration: "7", serverId: "server-1" },
    },
    { command: "metawork.mcp.applyConfiguration", payload: {} },
    {
      command: "metawork.mcp.applyConfiguration",
      payload: { serverId: "server-1" },
    },
    { command: "metawork.mcp.refreshCatalog", payload: {} },
  ]);
});

test("the fixed revision 1 contract keeps Models selection separate from Product execution identity", async () => {
  const calls = [];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      if (command === "metawork.tasks.create")
        return {
          accepted: true,
          taskId: "11",
          bindingEpoch: "13",
          projectId: null,
          mcpAuthority: { kind: "ready", selection: "none" },
          reason: null,
        };
      if (command === "metawork.tasks.run")
        return {
          accepted: true,
          taskId: "11",
          runId: "17",
          reason: null,
        };
      if (command === "metawork.tasks.compact")
        return {
          accepted: true,
          taskId: "11",
          operationId: "19",
          reason: null,
        };
      if (command === "metawork.tasks.restore")
        return {
          accepted: true,
          taskId: "11",
          attemptId: "23",
          reason: null,
        };
      if (command === "metawork.tasks.cancelCompact")
        return {
          taskId: "11",
          operationId: "19",
          cancelRequested: true,
        };
      if (command === "metawork.workspaces.refreshSkillCatalog")
        return { accepted: true, workspaceId: "7", reason: null };
      if (command === "metawork.skills.refreshCatalog")
        return { accepted: true, reason: null };
      if (command === "metawork.skills.setEnabled")
        return { applied: true, selectionRevision: "37", reason: null };
      if (command === "metawork.tasks.refreshSkillCatalog")
        return {
          accepted: false,
          taskId: "11",
          reason: "catalog_unavailable",
        };
      assert.fail(`unexpected command ${command}`);
    }),
  });

  assert.deepEqual(
    await client.tasks.create(
      {
        kind: "manual",
        workspaceId: "7",
        expectedWorkspaceEpoch: "29",
      },
      {
        targetModelRef: { sourceId: "metask", modelId: "model-4" },
        expectedSourceGeneration: "31",
        expectedCatalogGeneration: "37",
      },
      null,
      null,
      "manual",
      null,
    ),
    {
      accepted: true,
      taskId: "11",
      bindingEpoch: "13",
      projectId: null,
      mcpAuthority: { kind: "ready", selection: "none" },
      reason: null,
    },
  );
  assert.deepEqual(
    await client.run("11", "13", {
      kind: "skill",
      skillId: "builtin.review",
      catalogRevision: "catalog-revision",
      selectionRevision: "31",
      argumentValues: ["src/main.zig"],
    }),
    {
      accepted: true,
      taskId: "11",
      runId: "17",
      reason: null,
    },
  );
  assert.deepEqual(await client.tasks.compact("11", "13"), {
    accepted: true,
    taskId: "11",
    operationId: "19",
    reason: null,
  });
  assert.deepEqual(await client.restoreTask("11", "13"), {
    accepted: true,
    taskId: "11",
    attemptId: "23",
    reason: null,
  });
  await client.cancelCompact("11", "19");
  assert.deepEqual(await client.workspaces.refreshSkillCatalog("7", "29"), {
    accepted: true,
    workspaceId: "7",
    reason: null,
  });
  assert.deepEqual(await client.skills.refreshCatalog(), {
    accepted: true,
    reason: null,
  });
  assert.deepEqual(
    await client.skills.setEnabled(
      {
        scope: "project",
        workspaceId: "7",
        expectedWorkspaceEpoch: "29",
      },
      "review",
      "disabled",
      "catalog-revision",
      "31",
    ),
    { applied: true, selectionRevision: "37", reason: null },
  );
  assert.deepEqual(await client.refreshTaskSkillCatalog("11", "13"), {
    accepted: false,
    taskId: "11",
    reason: "catalog_unavailable",
  });
  assert.deepEqual(calls, [
    {
      command: "metawork.tasks.create",
      payload: {
        projectId: null,
        workspace: {
          kind: "manual",
          workspaceId: "7",
          expectedWorkspaceEpoch: "29",
        },
        modelSelection: {
          targetModelRef: { sourceId: "metask", modelId: "model-4" },
          expectedSourceGeneration: "31",
          expectedCatalogGeneration: "37",
        },
        expectedSkillCatalogRevision: null,
        expectedSkillSelectionRevision: null,
        approvalMode: "manual",
      },
    },
    {
      command: "metawork.tasks.run",
      payload: {
        taskId: "11",
        expectedBindingEpoch: "13",
        input: {
          kind: "skill",
          skillId: "builtin.review",
          catalogRevision: "catalog-revision",
          selectionRevision: "31",
          argumentValues: ["src/main.zig"],
        },
      },
    },
    {
      command: "metawork.tasks.compact",
      payload: { taskId: "11", expectedBindingEpoch: "13" },
    },
    {
      command: "metawork.tasks.restore",
      payload: { taskId: "11", expectedBindingEpoch: "13" },
    },
    {
      command: "metawork.tasks.cancelCompact",
      payload: { taskId: "11", operationId: "19" },
    },
    {
      command: "metawork.workspaces.refreshSkillCatalog",
      payload: { workspaceId: "7", expectedWorkspaceEpoch: "29" },
    },
    {
      command: "metawork.skills.refreshCatalog",
      payload: {},
    },
    {
      command: "metawork.skills.setEnabled",
      payload: {
        scope: "project",
        workspaceId: "7",
        expectedWorkspaceEpoch: "29",
        skillPolicyKey: "review",
        state: "disabled",
        expectedCatalogRevision: "catalog-revision",
        expectedSelectionRevision: "31",
      },
    },
    {
      command: "metawork.tasks.refreshSkillCatalog",
      payload: { taskId: "11", expectedBindingEpoch: "13" },
    },
  ]);
});

test("the retired Models setters have no client API", () => {
  const client = new BridgeClient({ bridge: bridgeWith(async () => null) });
  assert.equal(client.models.resetStore, undefined);
  assert.equal(client.selectModelsDefault, undefined);
  assert.equal(client.configureMetaskSelection, undefined);
});

test("a model menu read names its connection and accepts only its own answer", async () => {
  const calls = [];
  const models = [{ modelId: "glm-5.3", level: "busy" }];
  let requestId = "1";
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return { requestId, state: "ready", models };
    }),
  });
  assert.deepEqual(await client.models.readLoad("4"), {
    requestId: "1",
    state: "ready",
    models,
  });
  await assert.rejects(client.models.readLoad("4"));
  requestId = "3";
  assert.equal((await client.models.readLoad("5")).state, "ready");
  requestId = "4";
  models.splice(0, 1, { modelId: "glm-5.3", ratio: 0.059 });
  assert.deepEqual((await client.models.readRatios("5")).models, models);
  await assert.rejects(client.models.readRatios("5"));
  assert.deepEqual(calls, [
    {
      command: "metawork.models.readLoad",
      payload: { generation: "4", requestId: "1" },
    },
    {
      command: "metawork.models.readLoad",
      payload: { generation: "4", requestId: "2" },
    },
    {
      command: "metawork.models.readLoad",
      payload: { generation: "5", requestId: "3" },
    },
    {
      command: "metawork.models.readRatios",
      payload: { generation: "5", requestId: "4" },
    },
    {
      command: "metawork.models.readRatios",
      payload: { generation: "5", requestId: "5" },
    },
  ]);
});

test("a model's reasoning effort is set through Models and its two refusals stay distinct", async () => {
  const calls = [];
  const results = [
    { accepted: true, errorCode: "none" },
    { accepted: false, errorCode: "unavailable" },
    { accepted: false, errorCode: "persistence_failed" },
  ];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return results[calls.length - 1];
    }),
  });
  const kimi = { sourceId: "metask", modelId: "kimi-k3.1-pro" };
  for (const expected of results)
    assert.deepEqual(
      await client.models.setReasoningEffort(kimi, "max"),
      expected,
    );
  assert.deepEqual(calls[0], {
    command: "metawork.models.setReasoningEffort",
    payload: { modelRef: kimi, reasoningEffort: "max" },
  });
  for (const malformed of [
    { accepted: true, errorCode: "unavailable" },
    { accepted: false, errorCode: "custom_provider_persistence_unavailable" },
    { accepted: true, errorCode: "none", attemptId: null },
  ]) {
    const rejecting = new BridgeClient({
      bridge: bridgeWith(async () => malformed),
    });
    await assert.rejects(rejecting.models.setReasoningEffort(kimi, "low"));
  }
});

test("a Task's reasoning effort is set for the model it is shown with, and each refusal keeps its reason", async () => {
  const calls = [];
  const results = [
    { accepted: true, taskId: "11", reason: null },
    { accepted: false, taskId: "11", reason: "model_changed" },
    { accepted: false, taskId: "11", reason: "persistence_failed" },
  ];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return results[calls.length - 1];
    }),
  });
  const kimi = { sourceId: "metask", modelId: "kimi-k3.1-pro" };
  for (const expected of results)
    assert.deepEqual(
      await client.tasks.setReasoningEffort("11", kimi, "low"),
      expected,
    );
  assert.deepEqual(calls[0], {
    command: "metawork.tasks.setReasoningEffort",
    payload: { taskId: "11", modelRef: kimi, reasoningEffort: "low" },
  });
  for (const malformed of [
    { accepted: true, taskId: "12", reason: null },
    { accepted: true, taskId: "11", reason: "model_changed" },
    { accepted: false, taskId: "11", reason: null },
    { accepted: false, taskId: "11", reason: "unavailable" },
    { accepted: true, taskId: "11", reason: null, selectionRevision: "2" },
  ]) {
    const rejecting = new BridgeClient({
      bridge: bridgeWith(async () => malformed),
    });
    await assert.rejects(rejecting.tasks.setReasoningEffort("11", kimi, "low"));
  }
});

test("Run wire preserves expanded UTF-8 text with JSON escapes", async () => {
  const text = '界\n"'.repeat(52428) + "xxxx";
  assert.equal(new TextEncoder().encode(text).byteLength, 256 * 1024);
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      assert.equal(command, "metawork.tasks.run");
      assert.equal(JSON.parse(JSON.stringify(payload)).input.text, text);
      return { accepted: true, taskId: "1", runId: "2", reason: null };
    }),
  });
  await client.run("1", "1", { kind: "text", text });
});

test("sendInput addresses Task acceptance and validates its exact operation", async () => {
  const calls = [];
  const receipt = {
    operationId: "input-1",
    taskId: "1",
    outcome: "accepted",
    reason: null,
  };
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return receipt;
    }),
  });
  const input = { kind: "text", text: "follow up" };
  assert.deepEqual(
    await client.tasks.sendInput("input-1", "1", input, "current_run"),
    receipt,
  );
  assert.deepEqual(calls, [
    {
      command: "metawork.tasks.sendInput",
      payload: {
        operationId: "input-1",
        taskId: "1",
        input,
        delivery: "current_run",
      },
    },
  ]);
  for (const change of [
    { operationId: "other" },
    { taskId: "2" },
    { outcome: "submitted" },
    { reason: "task_busy" },
  ]) {
    const original = { ...receipt };
    Object.assign(receipt, change);
    await assert.rejects(
      client.tasks.sendInput("input-1", "1", input, "next_run"),
    );
    Object.assign(receipt, original);
  }
});

test("asking for a queued message in place of a Run names the Run", async () => {
  const calls = [];
  const answer = {
    taskId: "1",
    operationId: "input-1",
    accepted: false,
    reason: "run_changed",
  };
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return answer;
    }),
  });
  assert.deepEqual(
    await client.tasks.interruptWithInput("1", "4", "input-1"),
    answer,
  );
  assert.deepEqual(calls, [
    {
      command: "metawork.tasks.interruptWithInput",
      payload: { taskId: "1", runId: "4", operationId: "input-1" },
    },
  ]);
  answer.operationId = "input-2";
  await assert.rejects(client.tasks.interruptWithInput("1", "4", "input-1"));
});

test("queued and stopped message commands name the message, and Stop names only the Task", async () => {
  const calls = [];
  const answers = {
    "metawork.tasks.insertInput": {
      taskId: "1",
      operationId: "input-1",
      accepted: false,
      reason: "skill_run",
    },
    "metawork.tasks.withdrawInput": {
      taskId: "1",
      operationId: "input-1",
      withdrawn: true,
      reason: null,
    },
    "metawork.tasks.stopInput": {
      taskId: "1",
      operationId: "input-1",
      stopped: true,
      reason: null,
    },
    "metawork.tasks.deleteInput": {
      taskId: "1",
      operationId: "input-1",
      deleted: false,
      reason: "not_stopped",
    },
    "metawork.tasks.stop": { taskId: "1", stopRequested: true },
    "metawork.tasks.controlGoal": { taskId: "1", accepted: false },
  };
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return answers[command];
    }),
  });
  assert.deepEqual(
    await client.tasks.insertInput("1", "input-1"),
    answers["metawork.tasks.insertInput"],
  );
  assert.deepEqual(
    await client.tasks.withdrawInput("1", "input-1"),
    answers["metawork.tasks.withdrawInput"],
  );
  // An edit stops the message; the Host keeps it until it is deleted.
  assert.deepEqual(
    await client.tasks.stopInput("1", "input-1"),
    answers["metawork.tasks.stopInput"],
  );
  assert.deepEqual(
    await client.tasks.deleteInput("1", "input-1"),
    answers["metawork.tasks.deleteInput"],
  );
  // Every queued message stays in the record as stopped: Stop takes none
  // of them back to a draft.
  await client.tasks.stop("1");
  assert.equal(await client.tasks.controlGoal("1", "resume"), false);
  assert.deepEqual(calls, [
    {
      command: "metawork.tasks.insertInput",
      payload: { taskId: "1", operationId: "input-1" },
    },
    {
      command: "metawork.tasks.withdrawInput",
      payload: { taskId: "1", operationId: "input-1" },
    },
    {
      command: "metawork.tasks.stopInput",
      payload: { taskId: "1", operationId: "input-1" },
    },
    {
      command: "metawork.tasks.deleteInput",
      payload: { taskId: "1", operationId: "input-1" },
    },
    { command: "metawork.tasks.stop", payload: { taskId: "1" } },
    {
      command: "metawork.tasks.controlGoal",
      payload: { taskId: "1", action: "resume" },
    },
  ]);
  answers["metawork.tasks.controlGoal"].taskId = "2";
  await assert.rejects(client.tasks.controlGoal("1", "end"));
  // An answer about another message is not this one's.
  answers["metawork.tasks.withdrawInput"].operationId = "input-2";
  await assert.rejects(client.tasks.withdrawInput("1", "input-1"));
  answers["metawork.tasks.stopInput"].operationId = "input-2";
  await assert.rejects(client.tasks.stopInput("1", "input-1"));
  answers["metawork.tasks.deleteInput"].operationId = "input-2";
  await assert.rejects(client.tasks.deleteInput("1", "input-1"));
  answers["metawork.tasks.deleteInput"] = {
    taskId: "1",
    operationId: "input-1",
    deleted: true,
    reason: "not_stopped",
  };
  await assert.rejects(client.tasks.deleteInput("1", "input-1"));
});

test("deleteInput sends returnedToDraft only when explicitly set to true", async () => {
  const calls = [];
  const reply = {
    taskId: "1",
    operationId: "input-1",
    deleted: true,
    reason: null,
  };
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return reply;
    }),
  });
  assert.deepEqual(await client.tasks.deleteInput("1", "input-1"), reply);
  assert.deepEqual(
    await client.tasks.deleteInput("1", "input-1", { returnedToDraft: false }),
    reply,
  );
  assert.deepEqual(
    await client.tasks.deleteInput("1", "input-1", { returnedToDraft: true }),
    reply,
  );
  assert.deepEqual(calls, [
    {
      command: "metawork.tasks.deleteInput",
      payload: { taskId: "1", operationId: "input-1" },
    },
    {
      command: "metawork.tasks.deleteInput",
      payload: { taskId: "1", operationId: "input-1" },
    },
    {
      command: "metawork.tasks.deleteInput",
      payload: {
        taskId: "1",
        operationId: "input-1",
        returnedToDraft: true,
      },
    },
  ]);
});

test("turn-start answers name the exact message and question revision", async () => {
  const calls = [];
  const reply = {
    taskId: "1",
    operationId: "input-1",
    answered: true,
    reason: null,
  };
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return reply;
    }),
  });
  assert.deepEqual(
    await client.tasks.answerTurnStart("1", "input-1", "7", "retry"),
    reply,
  );
  assert.deepEqual(calls, [
    {
      command: "metawork.tasks.answerTurnStart",
      payload: {
        taskId: "1",
        operationId: "input-1",
        revision: "7",
        answer: "retry",
      },
    },
  ]);
  reply.operationId = "input-2";
  await assert.rejects(
    client.tasks.answerTurnStart("1", "input-1", "7", "continue_without"),
  );
});

test("continuing a turn sends its Run and the visible text, retrying it no text, and each is answered like a message", async () => {
  const calls = [];
  const answers = {
    "metawork.tasks.recover": {
      taskId: "1",
      operationId: "recover-1",
      outcome: "rejected",
      reason: "continue_unavailable",
    },
    "metawork.execution.restart": { outcome: "resumed" },
  };
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return answers[command];
    }),
  });
  assert.deepEqual(
    await client.tasks.recover("recover-1", "1", "7", {
      action: "continue",
      text: "Continue",
    }),
    answers["metawork.tasks.recover"],
  );
  const retry = { action: "retry", text: null };
  answers["metawork.tasks.recover"].operationId = "recover-2";
  await client.tasks.recover("recover-2", "1", "7", retry);
  assert.equal(await client.tasks.restartExecution(), "resumed");
  assert.deepEqual(calls, [
    {
      command: "metawork.tasks.recover",
      payload: {
        operationId: "recover-1",
        taskId: "1",
        sourceRunId: "7",
        action: "continue",
        text: "Continue",
      },
    },
    {
      command: "metawork.tasks.recover",
      payload: {
        operationId: "recover-2",
        taskId: "1",
        sourceRunId: "7",
        action: "retry",
        text: null,
      },
    },
    { command: "metawork.execution.restart", payload: {} },
  ]);
  // An answer for another Task, or a restart outcome nobody defined, is
  // not this one's.
  answers["metawork.tasks.recover"].taskId = "2";
  await assert.rejects(client.tasks.recover("recover-2", "1", "7", retry));
  answers["metawork.execution.restart"] = { outcome: "restarted" };
  await assert.rejects(client.tasks.restartExecution());
});

test("editInput decodes a busy Task refusal without sending Stop", async () => {
  const result = JSON.parse(
    readFileSync(
      new URL("../tests/product/edit_input_busy.fixture", import.meta.url),
      "utf8",
    ),
  );
  const calls = [];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return result;
    }),
  });
  const input = { kind: "text", text: "edited message" };
  const { operationId, taskId } = result;
  assert.deepEqual(
    await client.tasks.editInput(operationId, taskId, "2", input),
    result,
  );
  assert.deepEqual(calls, [
    {
      command: "metawork.tasks.editInput",
      payload: { operationId, taskId, runId: "2", input },
    },
  ]);
});

test("input timeout and late response never resend or retarget", async () => {
  let resolve,
    calls = 0;
  const client = new BridgeClient({
    commandTimeoutMs: 1,
    bridge: bridgeWith(() => {
      calls++;
      return new Promise((done) => {
        resolve = done;
      });
    }),
  });
  await assert.rejects(
    client.tasks.sendInput("lost", "1", { kind: "text", text: "next" }),
    BridgeCommandTimeoutError,
  );
  assert.equal(calls, 1);
  resolve({
    operationId: "lost",
    taskId: "1",
    outcome: "accepted",
    reason: null,
  });
  await new Promise((done) => setTimeout(done, 2));
  assert.equal(calls, 1);
});

test("a rejected snapshot advances the cache and preview security floors before notifications", async (ctx) => {
  const wire = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/product-view.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const observed = [],
    known = [];
  const previews = ctx.mock.method(
    FilePreviewLoader.prototype,
    "observeSecurityEpoch",
  );
  let data;
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, request) => {
      if (command === "metawork.app.snapshot") {
        known.push(request.known);
        data = Buffer.from(JSON.stringify(wire));
        return { snapshotId: "1", bytes: data.length, chunkBytes: data.length };
      }
      return {
        snapshotId: "1",
        offset: 0,
        bytes: data.length,
        data: data.toString("base64"),
      };
    }),
  });
  const unsubscribe = client.onAppRevision(assert.fail, assert.fail, (epoch) =>
    observed.push(epoch),
  );
  wire.securityEpoch = "1";
  await client.fetchSnapshot(wire.scope);
  wire.securityEpoch = "2";
  const task = wire.taskPage.task;
  wire.taskPage.task = { ...task, runs: [{ ...task.runs[0], process: null }] };
  await assert.rejects(
    client.fetchSnapshot(wire.scope),
    TaskDetailContractError,
  );
  wire.securityEpoch = "1";
  wire.taskPage.task = task;
  await assert.rejects(
    client.fetchSnapshot(wire.scope),
    /security epoch was revoked/,
  );
  assert.equal(known[1].securityEpoch, "1");
  assert.equal(known[2].securityEpoch, "0");
  assert.ok(Object.values(known[2].versions).every((v) => v === "0"));
  assert.deepEqual(observed, ["1", "2"]);
  assert.deepEqual(
    previews.mock.calls.map((c) => c.arguments[0]),
    ["1", "2"],
  );
  unsubscribe();
});

test("App security notifications are strict and bound to the connected document", async () => {
  let listener;
  const client = new BridgeClient({
    bridge: {
      invoke: async () => ({
        accepted: true,
        contractId: "metawork.renderer-bridge",
        contractRevision: 1,
        generation: "2",
        error: null,
        attachmentInput: { mode: "file_bytes", maxChunkBytes: "131072" },
      }),
      on: (_, consume) => {
        listener = consume;
        return () => {};
      },
    },
  });
  await client.connect();
  const observed = [],
    rejected = [];
  client.onAppRevision(
    (revision, epoch) => observed.push([revision, epoch]),
    (error) => rejected.push(error),
  );
  listener({ generation: "1", revision: "99", securityEpoch: "99" });
  assert.deepEqual(observed, []);
  listener({ generation: "2", revision: "3", securityEpoch: "4" });
  assert.deepEqual(observed, [["3", "4"]]);
  for (const malformed of [
    { revision: "3" },
    { generation: "2", revision: "3", securityEpoch: "0" },
    { generation: "2", revision: "3", securityEpoch: "4", extra: true },
  ])
    listener(malformed);
  assert.equal(rejected.length, 3);
});

test("Skill import commands bind targets and revisions without source authority in Renderer", async () => {
  const calls = [];
  const preview = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/skill-import-preview.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      if (command.endsWith("chooseImport") || command.endsWith("prepareImport"))
        return payload.target === null ? { status: "cancelled" } : preview;
      return {
        accepted: true,
        installId: preview.installId,
        verificationPending: true,
        reason: null,
      };
    }),
  });
  await client.skills.chooseImport("package", {
    kind: "project",
    workspaceId: "1",
    workspaceEpoch: "3",
  });
  await client.skills.prepareImport("7", "2", { kind: "personal" });
  await client.skills.install("7", "3", "replace_directory");
  await client.skills.reimport("8", "1", "update");
  await client.skills.prepareImport("9", "4", null);
  const externalUninstall = JSON.parse(
    readFileSync(
      new URL(
        "../src/bridge/skill_uninstall_external.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  await client.skills.uninstallExternal(
    externalUninstall.skillId,
    externalUninstall.expectedCatalogRevision,
  );
  assert.deepEqual(calls, [
    {
      command: "metawork.skills.chooseImport",
      payload: {
        kind: "package",
        target: {
          kind: "project",
          workspaceId: "1",
          expectedWorkspaceEpoch: "3",
          installId: null,
        },
      },
    },
    {
      command: "metawork.skills.prepareImport",
      payload: {
        previewId: "7",
        preparationRevision: "2",
        target: {
          kind: "personal",
          workspaceId: null,
          expectedWorkspaceEpoch: null,
          installId: null,
        },
      },
    },
    {
      command: "metawork.skills.install",
      payload: {
        previewId: "7",
        preparationRevision: "3",
        confirmation: "replace_directory",
      },
    },
    {
      command: "metawork.skills.reimport",
      payload: {
        previewId: "8",
        preparationRevision: "1",
        confirmation: "update",
      },
    },
    {
      command: "metawork.skills.prepareImport",
      payload: { previewId: "9", preparationRevision: "4", target: null },
    },
    {
      command: "metawork.skills.uninstallExternal",
      payload: externalUninstall,
    },
  ]);
});

test("Task creation can request a project for the chosen directory with the shared Host payload", async () => {
  const fixture = JSON.parse(
    readFileSync(
      new URL("../src/bridge/task_create_project.fixture", import.meta.url),
      "utf8",
    ),
  );
  const accepted = {
    accepted: true,
    taskId: "1",
    projectId: "1",
    bindingEpoch: "1",
    mcpAuthority: { kind: "unavailable", selection: null },
    reason: null,
  };
  let result = accepted;
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      assert.equal(command, "metawork.tasks.create");
      assert.deepEqual(payload, fixture);
      return result;
    }),
  });
  const create = () =>
    client.tasks.create(
      fixture.workspace,
      fixture.modelSelection,
      fixture.expectedSkillCatalogRevision,
      fixture.expectedSkillSelectionRevision,
      fixture.approvalMode,
      fixture.projectId,
    );
  assert.deepEqual(await create(), accepted);
  result = {
    accepted: false,
    taskId: null,
    projectId: null,
    bindingEpoch: null,
    mcpAuthority: null,
    reason: "workspace_changed",
  };
  assert.deepEqual(await create(), result);
});

test("Workspace opening sends only identity and epoch and decodes shared Host results", async () => {
  const fixture = JSON.parse(
    readFileSync(
      new URL("../src/bridge/workspace_open.fixture", import.meta.url),
      "utf8",
    ),
  );
  let response = fixture.opened;
  const calls = [];
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return response;
    }),
  });
  assert.deepEqual(await client.workspaces.open("1", "7"), fixture.opened);
  assert.deepEqual(calls, [
    {
      command: "metawork.workspaces.open",
      payload: { workspaceId: "1", expectedWorkspaceEpoch: "7" },
    },
  ]);
  for (const reason of [
    "workspace_unavailable",
    "directory_unavailable",
    "system_open_failed",
  ]) {
    response = fixture[reason];
    assert.deepEqual(await client.workspaces.open("1", "7"), {
      opened: false,
      reason,
    });
  }
  for (const invalid of [
    { opened: "true" },
    { opened: true, path: "C:/outside" },
    {},
    { outcome: "opened" },
    { opened: false },
    { opened: false, reason: null },
    { opened: false, reason: "unavailable" },
    { opened: false, reason: "directory_unavailable", path: "C:/outside" },
    { opened: true, reason: "system_open_failed" },
  ]) {
    response = invalid;
    await assert.rejects(
      client.workspaces.open("1", "7"),
      /Invalid Host contract/,
    );
  }
});

for (const [method, command] of [
  ["remove", "metawork.workspaces.remove"],
  ["removeProject", "metawork.workspaces.removeProject"],
])
  test(`workspaces.${method} sends exact identity and epoch and decodes shared Host results`, async () => {
    const fixture = JSON.parse(
      readFileSync(
        new URL("../src/bridge/workspace_removal.fixture", import.meta.url),
        "utf8",
      ),
    );
    let response = fixture.accepted;
    const calls = [];
    const client = new BridgeClient({
      bridge: bridgeWith(async (command, payload) => {
        calls.push({ command, payload });
        return response;
      }),
    });
    assert.deepEqual(
      await client.workspaces[method]("1", "7"),
      fixture.accepted,
    );
    assert.deepEqual(calls, [
      {
        command,
        payload: { workspaceId: "1", expectedWorkspaceEpoch: "7" },
      },
    ]);
    for (const result of Object.values(fixture)) {
      response = result;
      assert.deepEqual(await client.workspaces[method]("1", "7"), result);
    }
    for (const invalid of [
      { ...fixture.accepted, workspaceId: "2" },
      { ...fixture.accepted, workspaceId: "0" },
      { ...fixture.accepted, reason: "workspace_changed" },
      { ...fixture.changed, reason: null },
      { ...fixture.changed, reason: "unknown" },
      { ...fixture.accepted, path: "/tmp/project" },
    ]) {
      response = invalid;
      await assert.rejects(
        client.workspaces[method]("1", "7"),
        /Invalid Host contract/,
      );
    }
  });

test("pin commands send exact targets and decode strict Host results", async () => {
  const calls = [];
  let response = { applied: true, taskId: "3", pinned: true, reason: null };
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return response;
    }),
  });
  assert.deepEqual(await client.tasks.setPinned("3", true), response);
  response = { accepted: false, workspaceId: "1", reason: "workspace_changed" };
  assert.deepEqual(
    await client.workspaces.setProjectPinned("1", "7", false),
    response,
  );
  assert.deepEqual(calls, [
    {
      command: "metawork.tasks.setPinned",
      payload: { taskId: "3", pinned: true },
    },
    {
      command: "metawork.workspaces.setProjectPinned",
      payload: { workspaceId: "1", expectedWorkspaceEpoch: "7", pinned: false },
    },
  ]);
  response = { applied: true, taskId: "4", pinned: true, reason: null };
  await assert.rejects(
    client.tasks.setPinned("3", true),
    /Invalid Host contract/,
  );
  response = { accepted: true, workspaceId: "1", reason: "workspace_changed" };
  await assert.rejects(
    client.workspaces.setProjectPinned("1", "7", true),
    /Invalid Host contract/,
  );
});

test("MCP installation cancellation carries exact identity and strict results", async () => {
  const calls = [];
  let result = { outcome: "saved", desiredGeneration: "9" };
  const client = new BridgeClient({
    bridge: bridgeWith(async (command, payload) => {
      calls.push({ command, payload });
      return result;
    }),
  });
  assert.deepEqual(
    await client.mcp.cancelInstallation("server-1", "7"),
    result,
  );
  assert.deepEqual(calls[0], {
    command: "metawork.mcp.cancelInstallation",
    payload: { serverId: "server-1", installationRevision: "7" },
  });
  result = { outcome: "saved", desiredGeneration: "9", secret: "unexpected" };
  await assert.rejects(
    client.mcp.cancelInstallation("server-1", "7"),
    /Invalid Host contract/,
  );
});
