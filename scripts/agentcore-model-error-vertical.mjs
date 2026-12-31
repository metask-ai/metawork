import { fixtureModelSelection } from "./test-support/fixture-model-selection.mjs";
import assert from "node:assert/strict";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";

// Runs only in the desktop harness's isolated profile and loopback provider.
export async function runModelErrorVertical({
  invoke,
  runPrepared,
  snapshot,
  poll,
  provider,
  connect,
  stop,
  restart,
  resize,
  dataRoot,
  evidenceDir,
}) {
  const timeout = 60_000;
  const hostOnlyCredential = "model-error-new-host-only-fixture-key";
  const instruction =
    "Show a safe model error without replaying this instruction.";
  const accepted = (result) =>
    assert.equal(
      result?.accepted,
      true,
      `fixture mutation was not accepted: ${JSON.stringify(result)}`,
    );
  await mkdir(evidenceDir, { recursive: true });
  const initial = await snapshot();
  const accountBefore = initial.account;
  const chosen = await invoke("metawork.workspaces.choose", {});
  assert.equal(chosen.selected, true);
  const ready = await snapshot();
  const workspace = ready.workspaces.find(
    (item) => item.id === chosen.workspaceId,
  );
  const created = await invoke("metawork.tasks.create", {
    projectId: null,
    workspace: {
      kind: "manual",
      workspaceId: workspace.id,
      expectedWorkspaceEpoch: workspace.epoch,
    },

    modelSelection: fixtureModelSelection(ready),
    expectedSkillCatalogRevision: null,
    expectedSkillSelectionRevision: null,
    approvalMode: "manual",
  });
  accepted(created);
  const taskId = created.taskId;
  assert.equal(
    (
      await invoke("metawork.tasks.rename", {
        taskId,
        title: "Model error acceptance",
      })
    ).renamed,
    true,
  );
  await poll(
    async () => {
      const task = (await snapshot({ taskId })).tasks.find(
        (item) => item.id === taskId,
      );
      return task?.skillCatalog.availability === "ready";
    },
    timeout,
    "Task Skill catalog finishes asynchronous admission",
  );
  const servedBefore = provider.served;
  let entered = false;
  let release;
  const gate = new Promise((resolve) => {
    release = resolve;
  });
  provider.enqueue(async () => {
    entered = true;
    await gate;
    return {
      status: 401,
      body: JSON.stringify({
        error: {
          type: "authentication_error",
          message: `MODEL_ERROR_VERTICAL ${hostOnlyCredential} rejected`,
        },
      }),
    };
  });
  accepted(
    await runPrepared({
      taskId,
      expectedBindingEpoch: created.bindingEpoch,
      input: { kind: "text", text: instruction },
    }),
  );
  await poll(
    () => entered,
    timeout,
    "Core has captured the original request credential",
  );
  // Replace and verify the next execution credential while the original Core
  // request stays in flight. The new key is known to Host and absent from Core.
  let source = (await snapshot()).models.customProviders[0];
  accepted(
    await invoke("metawork.models.customProviders.replaceCredential", {
      providerId: source.id,
      expectedProviderRevision: source.providerRevision,
      apiKey: hostOnlyCredential,
    }),
  );
  provider.expectModelProbeCredential(hostOnlyCredential);
  source = (await snapshot()).models.customProviders[0];
  accepted(
    await invoke("metawork.models.customModels.test", {
      model: { sourceId: source.id, modelId: "claude-sonnet-4-20250514" },
      expectedProviderRevision: source.providerRevision,
      expectedSourceGeneration: source.sourceGeneration,
      expectedCatalogGeneration: source.catalogGeneration,
    }),
  );
  const connected = await poll(
    async () => {
      const current = await snapshot();
      return current.models.customProviders[0].models.some(
        (item) => item.testStatus === "connected",
      )
        ? current
        : null;
    },
    timeout,
    "replacement credential passes the explicit connection test",
  );
  source = connected.models.customProviders[0];
  // Admit the new credential to a real independent Task while the original
  // Run keeps its frozen execution. Its owned copy protects shared projections.
  accepted(
    await invoke("metawork.tasks.create", {
      projectId: null,
      workspace: {
        kind: "manual",
        workspaceId: workspace.id,
        expectedWorkspaceEpoch: workspace.epoch,
      },
      modelSelection: fixtureModelSelection(connected),
      expectedSkillCatalogRevision: null,
      expectedSkillSelectionRevision: null,
      approvalMode: "manual",
    }),
  );
  const prepared = await poll(
    async () => {
      const current = await snapshot();
      return current.models.customProviders[0].models.some(
        (item) => item.testStatus === "connected",
      ) &&
        current.newTaskAdmission.available &&
        current.models.customProviders[0].sourceGeneration !==
          ready.models.customProviders[0].sourceGeneration
        ? current
        : null;
    },
    timeout,
    "Host owns the newly verified execution key without changing the active Core request",
  );
  const modelsBefore = prepared.models;
  release();
  const readTask = async () =>
    (await snapshot({ taskId })).tasks.find((item) => item.id === taskId);
  const terminalTask = await poll(
    async () => {
      const task = await readTask();
      return task?.runs.at(-1)?.terminal ? task : null;
    },
    timeout,
    "real AgentCore model error reaches Product terminal",
  );
  const run = terminalTask.runs.at(-1);
  assert.equal(run.terminal.cause, "provider_failure");
  const detail = run.terminal.modelError;
  assert.equal(detail.category, "authentication");
  assert.equal(detail.httpStatus, 401);
  assert.equal(detail.source, "custom_provider");
  assert.equal(run.terminal.feedback.guidance, "model_settings");
  assert.equal(run.terminal.feedback.reason, null);
  // Feedback is guidance and reason only: nothing prepares the input again.
  assert.equal("offerInputPreparation" in run.terminal.feedback, false);
  assert.equal(run.terminal.executionLoss, null);
  assert.equal(
    detail.hostRedacted,
    true,
    "Host must mark its own credential cleaning",
  );
  assert.match(detail.message, /MODEL_ERROR_VERTICAL/);
  assert.equal(
    JSON.stringify(terminalTask).includes(hostOnlyCredential),
    false,
  );
  assert.equal(
    provider.served,
    servedBefore + 1,
    "request retryability must not replay a Run",
  );
  const after = await snapshot();
  assert.deepEqual(after.account, accountBefore);
  assert.deepEqual(
    after.models,
    modelsBefore,
    "model error must not invalidate catalog or test authority",
  );
  let webview = await connect();
  const selectTask = async (selectedTaskId = taskId) =>
    poll(
      () =>
        webview.evaluate(`(() => {
    const dialog=document.querySelector('[role=dialog]');
    const skip=dialog && [...dialog.querySelectorAll('button')].find(item=>/暂时跳过|Skip for now/.test(item.textContent));
    if(skip){skip.click();return false;}
    const row=[...document.querySelectorAll('.task-list-item')].find(item=>item.dataset.taskId===${JSON.stringify(selectedTaskId)});
    if(!row)return false; if(row.getAttribute('aria-current')!=='page'){row.click();return false;}
    return !!document.querySelector('button.run-options');
  })()`),
      timeout,
      "Renderer displays the selected real failed Run",
    );
  const key = async (key, code, windowsVirtualKeyCode) => {
    for (const type of ["keyDown", "keyUp"])
      await webview.send("Input.dispatchKeyEvent", {
        type,
        key,
        code,
        windowsVirtualKeyCode,
        nativeVirtualKeyCode: windowsVirtualKeyCode,
        ...(type === "keyDown" && key === "Enter"
          ? { text: "\r", unmodifiedText: "\r" }
          : {}),
      });
  };
  const openRunMenu = async () => {
    await webview.evaluate(
      "document.querySelector('button.run-options').scrollIntoView({block:'center'});document.querySelector('button.run-options').focus()",
    );
    await key("Enter", "Enter", 13);
    await poll(
      () => webview.evaluate("!!document.querySelector('[role=menuitem]')"),
      timeout,
      "keyboard opens Run actions",
    );
  };
  const chooseRunAction = async (pattern) => {
    await openRunMenu();
    await webview.evaluate(
      `(() => {const item=[...document.querySelectorAll('[role=menuitem]')].find(item=>new RegExp(${JSON.stringify(pattern)}).test(item.textContent));if(!item)throw new Error('Run action missing');item.focus();})()`,
    );
    await key("Enter", "Enter", 13);
  };
  const checkErrorReport = async (expectedMessage) => {
    const message = JSON.stringify(expectedMessage);
    assert.equal(
      await webview.evaluate(
        `document.querySelector('.run-service-message')?.textContent === ${message} &&
          !document.querySelector('.run-terminal-activity').textContent.includes(${JSON.stringify(hostOnlyCredential)})`,
      ),
      true,
      "the failure card shows the Host-cleaned message without the credential",
    );
    await chooseRunAction("反馈此错误|Report this error");
    const dialog = ".feedback-dialog[role=dialog]";
    await poll(
      () => webview.evaluate(`!!document.querySelector('${dialog} textarea')`),
      timeout,
      "the Run menu opens the error report directly",
    );
    assert.equal(
      await webview.evaluate(`(() => {
        const dialog = document.querySelector('${dialog}');
        const reason = document.querySelector('.run-terminal-activity .ai-activity-copy p').textContent;
        return !!reason && dialog.textContent.includes(reason) &&
          !dialog.textContent.includes(${message}) &&
          !dialog.textContent.includes(${JSON.stringify(hostOnlyCredential)});
      })()`),
      true,
      "the report shows the same reason without provider text or credentials",
    );
    await key("Escape", "Escape", 27);
    await poll(
      () => webview.evaluate(`!document.querySelector('${dialog}')`),
      timeout,
      "Escape closes the report without sending it",
    );
  };
  try {
    await webview.send("Page.bringToFront");
    await webview.send("Emulation.setFocusEmulationEnabled", { enabled: true });
    await selectTask();
    await checkErrorReport(detail.message);
    for (const width of [1320, 390]) {
      await resize(width, 900);
      for (const theme of ["light", "dark"]) {
        await webview.evaluate(
          "new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve)))",
        );
        await webview.evaluate(
          `document.documentElement.dataset.theme=${JSON.stringify(theme)}; document.querySelector('.run-terminal-feedback').scrollIntoView({block:'center'})`,
        );
        assert.equal(
          await webview.evaluate(
            "(() => {const el=document.querySelector('.run-terminal-feedback'),r=el.getBoundingClientRect();return el.scrollWidth<=el.clientWidth+1 && r.left>=0 && r.right<=innerWidth+1 && el.querySelector('button.run-options').getBoundingClientRect().height>=32;})()",
          ),
          true,
        );
        const png = await webview.send("Page.captureScreenshot", {
          format: "png",
          captureBeyondViewport: false,
        });
        await writeFile(
          path.join(evidenceDir, `${width}-${theme}.png`),
          Buffer.from(png.data, "base64"),
        );
      }
    }
    await webview.evaluate(`(() => {
      const button=[...document.querySelectorAll('.run-terminal-actions button')].find(item=>/打开模型设置|Open model settings/.test(item.textContent));
      if(!button || button.disabled)throw new Error('model settings recovery missing');button.click();
    })()`);
    assert.equal(provider.served, servedBefore + 1);
    await key("Escape", "Escape", 27);
    // The settings page is the card's action. The Run's menu offers to
    // continue the turn exactly when the Host does; nothing fills the
    // Composer, and nothing is sent until the user chooses.
    const continueOffered =
      (await readTask()).runs.at(-1).recovery?.action === "continue";
    await openRunMenu();
    assert.equal(
      await webview.evaluate(
        "[...document.querySelectorAll('[role=menuitem]')].some(item=>/^(继续|Continue)$/.test(item.textContent.trim()))",
      ),
      continueOffered,
      "the Run menu offers Continue only as the Host does",
    );
    assert.equal(
      await webview.evaluate(
        "[...document.querySelectorAll('[role=menuitem]')].some(item=>/填回输入框|Copy to input box/.test(item.textContent))",
      ),
      false,
      "no Run action copies the input to the Composer",
    );
    await key("Escape", "Escape", 27);
    assert.equal(
      await webview.evaluate(
        "(() => {const composer=document.querySelector('.composer-shell textarea');return composer?.value==='';})()",
      ),
      true,
      "the Composer stays as it was",
    );
    assert.equal(provider.served, servedBefore + 1);
  } finally {
    webview.close();
  }
  const historyPath = path.join(
    dataRoot,
    "workbench",
    "workbench-history.sqlite",
  );
  const taskKey = Buffer.alloc(8);
  taskKey.writeBigUInt64BE(BigInt(taskId));
  const persisted = await poll(
    async () => {
      const database = new DatabaseSync(historyPath, { readOnly: true });
      try {
        const row = database
          .prepare(
            "SELECT model_error_json FROM runs WHERE task_id=? ORDER BY ordinal DESC LIMIT 1",
          )
          .get(taskKey);
        return row?.model_error_json ? JSON.parse(row.model_error_json) : null;
      } finally {
        database.close();
      }
    },
    timeout,
    "actual SQL writer commits safe error detail",
  );
  assert.equal(persisted.category, detail.category);
  assert.equal(persisted.source, detail.source);
  assert.equal(persisted.host_redacted, true);
  assert.equal(JSON.stringify(persisted).includes(hostOnlyCredential), false);
  await stop();
  assert.equal(
    (await readFile(historyPath)).includes(Buffer.from(hostOnlyCredential)),
    false,
  );
  const legacyPath = path.join(
    dataRoot,
    "workbench",
    "workbench-history.store",
  );
  const retiredBytes = Buffer.from(
    "retired, unreadable legacy source: preserve exact bytes\n",
  );
  await writeFile(legacyPath, retiredBytes);
  await restart();
  const restored = await readTask();
  assert.deepEqual(restored.runs.at(-1).terminal.modelError, detail);
  assert.deepEqual(
    restored.runs.at(-1).terminal.feedback,
    run.terminal.feedback,
  );
  assert.deepEqual(await readFile(legacyPath), retiredBytes);
  assert.equal(
    provider.served,
    servedBefore + 1,
    "history restore must not contact provider",
  );
  webview = await connect();
  try {
    await selectTask();
    await checkErrorReport(restored.runs.at(-1).terminal.modelError.message);
  } finally {
    webview.close();
  }
  // A real Core payment failure must not manufacture an incomplete file observation.
  // This loopback Custom Provider tests classification and UI, not Metask billing.
  const paymentReady = await poll(
    async () => {
      const current = await snapshot();
      return current.newTaskAdmission.available ? current : null;
    },
    timeout,
    "execution authority is ready after history restart",
  );
  const paymentWorkspace = paymentReady.workspaces.find(
    (item) => item.id === chosen.workspaceId,
  );
  const paymentCreated = await invoke("metawork.tasks.create", {
    projectId: null,
    workspace: {
      kind: "manual",
      workspaceId: paymentWorkspace.id,
      expectedWorkspaceEpoch: paymentWorkspace.epoch,
    },

    modelSelection: fixtureModelSelection(paymentReady),
    expectedSkillCatalogRevision: null,
    expectedSkillSelectionRevision: null,
    approvalMode: "manual",
  });
  accepted(paymentCreated);
  const paymentTaskId = paymentCreated.taskId;
  assert.equal(
    (
      await invoke("metawork.tasks.rename", {
        taskId: paymentTaskId,
        title: "Payment error acceptance",
      })
    ).renamed,
    true,
  );
  const readPaymentTask = async () =>
    (await snapshot({ taskId: paymentTaskId })).tasks.find(
      (item) => item.id === paymentTaskId,
    );
  const servedBeforePayment = provider.served;
  provider.enqueue(() => ({
    status: 402,
    body: JSON.stringify({
      error: {
        type: "billing_error",
        message: "PAYMENT_ERROR_VERTICAL fixture account requires payment",
      },
    }),
  }));
  accepted(
    await runPrepared({
      taskId: paymentTaskId,
      expectedBindingEpoch: paymentCreated.bindingEpoch,
      input: {
        kind: "text",
        text: "Verify the payment error notice without file changes.",
      },
    }),
  );
  const paymentRun = await poll(
    async () => {
      const latest = (await readPaymentTask())?.runs.at(-1);
      return latest?.terminal ? latest : null;
    },
    timeout,
    "canonical Core payment failure reaches Product",
  );
  assert.equal(paymentRun.terminal.cause, "provider_failure");
  if (provider.error) throw provider.error;
  assert.equal(paymentRun.terminal.modelError.category, "payment_required");
  assert.equal(paymentRun.terminal.modelError.source, "custom_provider");
  // The provider's quota is topped up with that provider, not in MetaWork.
  assert.equal(paymentRun.terminal.feedback.guidance, "none");
  assert.deepEqual(paymentRun.fileChanges, {
    observation: "complete",
    changes: [],
  });
  assert.equal(paymentRun.tools.length, 0);
  assert.equal(provider.served, servedBeforePayment + 1);
  // Continue is the Host's decision on the whole Task, read with the Run.
  const paymentContinue = paymentRun.recovery?.action === "continue";
  webview = await connect();
  try {
    await selectTask(paymentTaskId);
    // Without a settings entry the card's one action is the continuation
    // the Host offers, if it offers one.
    assert.equal(
      await webview.evaluate(
        `(() => {const actions=[...document.querySelectorAll('.run-terminal-actions button')];return ${JSON.stringify(paymentContinue)} ? actions.length===1 && actions[0].dataset.primary==='true' && /^(继续|Continue)$/.test(actions[0].textContent.trim()) : actions.length===0;})()`,
      ),
      true,
    );

    for (const width of [1320, 390]) {
      await resize(width, 900);
      for (const theme of ["light", "dark"]) {
        await webview.evaluate(
          `document.documentElement.dataset.theme=${JSON.stringify(theme)}; document.querySelector('.run-terminal-activity').scrollIntoView({block:'center'})`,
        );
        await webview.evaluate(
          "new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve)))",
        );
        const observation = await webview.evaluate(`(() => {
          const notice=document.querySelector('.run-terminal-activity'), r=notice.getBoundingClientRect();
          const action=notice.querySelector('.run-terminal-actions button');
          const retry=document.querySelector('button.run-options');
          const actionFits=${JSON.stringify(paymentContinue)} ? !!action && action.dataset.primary==='true' && action.getBoundingClientRect().height>=44 : !action;
          return {text:notice.textContent, notices:document.querySelectorAll('.run-terminal-activity').length,
            fits:notice.scrollWidth<=notice.clientWidth+1 && r.left>=0 && r.right<=innerWidth+1,
            controls:actionFits && !!retry && retry.getBoundingClientRect().height>=32,
            dialogOpen:!!document.querySelector('[role=dialog]'),
            fileWarning:[...document.querySelectorAll('[role=status]')].some(item=>/未能完整确认|could not fully verify/i.test(item.textContent))};
        })()`);
        assert.equal(observation.notices, 1);
        assert.equal(observation.fits, true);
        assert.equal(observation.controls, true);
        assert.equal(observation.dialogOpen, false);
        assert.ok(
          observation.text.includes(paymentRun.terminal.modelError.message),
        );
        assert.equal(observation.fileWarning, false);
        assert.match(observation.text, /付款|payment/i);
        assert.doesNotMatch(observation.text, /登录|sign-in|余额|balance/i);
        const png = await webview.send("Page.captureScreenshot", {
          format: "png",
          captureBeyondViewport: false,
        });
        await writeFile(
          path.join(evidenceDir, `payment-${width}-${theme}.png`),
          Buffer.from(png.data, "base64"),
        );
      }
    }
  } finally {
    webview.close();
  }
  await stop();
  await restart();
  const restoredPaymentRun = (await readPaymentTask()).runs.at(-1);
  assert.deepEqual(
    restoredPaymentRun.terminal.modelError,
    paymentRun.terminal.modelError,
  );
  assert.deepEqual(restoredPaymentRun.fileChanges, paymentRun.fileChanges);
  assert.equal(
    provider.served,
    servedBeforePayment + 1,
    "payment history restore must not resend a request",
  );
  await writeFile(
    path.join(evidenceDir, "result.json"),
    JSON.stringify(
      {
        platform: process.platform,
        taskId,
        runId: run.id,
        modelError: detail,
        hostCredentialScrubbed: true,
        accountAndModelsUnchanged: true,
        explicitSettingsAndComposerOnlyRetry: true,
        sqliteReopen: true,
        retiredStoreUnchanged: true,
        keyboardDisclosure: true,
        paymentTaskId,
        paymentRunId: paymentRun.id,
        paymentError: paymentRun.terminal.modelError,
        paymentObservationCompleteWithZeroRecords: true,
        paymentSqliteReopen: true,
        paymentActionHierarchy: true,
        externalMetaskBillingVerified: false,
        widths: [1320, 390],
        themes: ["light", "dark"],
      },
      null,
      2,
    ),
  );
  console.log(
    "Real AgentCore → Product → Bridge → Renderer → SQLite restart model-error acceptance passed:",
    evidenceDir,
  );
}
