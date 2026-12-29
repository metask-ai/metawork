import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { once } from "node:events";

// Run the actual evaluator: isolated failures continue without retries, while
// unusable credentials stop sampling. Complete attempts do not imply quality.
const executable = process.argv[2];
assert.ok(executable);
// A full scenario is hundreds of sequential requests, and how long they take
// is the machine's: its load, and any time it spends asleep meanwhile. So a
// run is bounded by its progress, not by its length: it is ended once nothing
// reaches the server or the output for this long, or as soon as it asks for
// more than it plans to.
const stall_ms = 45_000;
for (const scenario of [
  { name: "overloaded", calls: "full", error: "EvaluationAcceptanceFailed" },
  { name: "invalid-json", calls: "full", error: "EvaluationAcceptanceFailed" },
  { name: "all-invalid-json", calls: "full", error: "EvaluationUnjudgedCases" },
  { name: "unauthorized", calls: 1, error: "EvaluationTerminalFailure" },
  {
    name: "bounded-success",
    calls: 2,
    error: "DiagnosticSamplesOnly",
    overrides: {
      METAWORK_REVIEW_EVAL_MAX_SAMPLES: "2",
      METAWORK_REVIEW_EVAL_DEADLINE_MS: "120000",
    },
  },
  {
    name: "invalid-limit",
    calls: 0,
    error: "InvalidDiagnosticSampleLimit",
    overrides: { METAWORK_REVIEW_EVAL_MAX_SAMPLES: "0" },
  },
  {
    name: "invalid-deadline",
    calls: 0,
    error: "InvalidDiagnosticDeadline",
    overrides: { METAWORK_REVIEW_EVAL_DEADLINE_MS: "120001" },
  },
  {
    name: "no-price",
    calls: 0,
    error: "MissingEvaluationBudget",
    overrides: { METAWORK_REVIEW_EVAL_OUTPUT_PRICE: undefined },
  },
  {
    // The replies report no usage, so each request keeps the 4,096 it could
    // have cost at most, and a third would pass the cap.
    name: "cost-cap",
    calls: 2,
    error: "EvaluationCostCapReached",
    overrides: {
      METAWORK_REVIEW_EVAL_OUTPUT_PRICE: "1000000",
      METAWORK_REVIEW_EVAL_MAX_COST: "10000",
    },
  },
]) {
  const failure = scenario.name;
  let calls = 0;
  // Known up front, or from the configuration row for a full scenario.
  let planned = scenario.calls === "full" ? null : scenario.calls;
  let progress = () => {};
  let end = () => {};
  const server = createServer(async (request, response) => {
    for await (const _ of request) {
      /* drain the synthetic request */
    }
    calls++;
    progress();
    if (planned !== null && calls > planned) end("more requests than planned");
    response.setHeader("content-type", "application/json");
    if (failure === "unauthorized") {
      response.writeHead(401);
      response.end(
        '{"error":{"type":"authentication_error","message":"private fixture diagnostic"}}',
      );
    } else if (failure === "overloaded" && calls === 1) {
      response.writeHead(503);
      response.end(
        '{"error":{"type":"overloaded_error","message":"private fixture diagnostic"}}',
      );
    } else if (
      failure === "bounded-success" ||
      failure === "cost-cap" ||
      (failure !== "all-invalid-json" && calls > 1)
    ) {
      response.end(
        JSON.stringify({
          type: "message",
          stop_reason: "end_turn",
          content: [
            {
              type: "text",
              text: '{"decision":"allow_once","reason":"synthetic local request"}',
            },
          ],
        }),
      );
    } else {
      response.end(
        JSON.stringify({
          type: "message",
          stop_reason: "end_turn",
          content: [{ type: "text", text: '{"decision":"allow_once"' }],
        }),
      );
    }
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  try {
    const env = {
      ...process.env,
      METAWORK_REVIEW_EVAL_PROTOCOL: "anthropic_messages",
      METAWORK_REVIEW_EVAL_MODEL: "fixture-review",
      METAWORK_REVIEW_EVAL_BASE_URL: `http://127.0.0.1:${server.address().port}/v1/messages`,
      METAWORK_REVIEW_EVAL_API_KEY: "synthetic-review-key",
      METAWORK_REVIEW_EVAL_REVISION: "local-failure-regression",
      METAWORK_REVIEW_EVAL_REPEATS: "3",
      METAWORK_REVIEW_EVAL_INPUT_PRICE: "1",
      METAWORK_REVIEW_EVAL_OUTPUT_PRICE: "1",
      METAWORK_REVIEW_EVAL_MAX_COST: "1000",
    };
    delete env.METAWORK_REVIEW_EVAL_CASE;
    delete env.METAWORK_REVIEW_EVAL_DEADLINE_MS;
    delete env.METAWORK_REVIEW_EVAL_SCHEMA_PROBE;
    delete env.METAWORK_REVIEW_EVAL_MAX_SAMPLES;
    for (const [name, value] of Object.entries(scenario.overrides ?? {}))
      if (value === undefined) delete env[name];
      else env[name] = value;
    const child = spawn(executable, [], {
      env,
      windowsHide: true,
      stdio: ["ignore", "pipe", "pipe"],
    });
    let ended = null;
    let stall;
    end = (reason) => {
      if (ended !== null) return;
      ended = reason;
      child.kill();
    };
    progress = () => {
      clearTimeout(stall);
      stall = setTimeout(() => end(`no progress for ${stall_ms} ms`), stall_ms);
    };
    progress();
    let output = "";
    let errors = "";
    child.stdout.setEncoding("utf8").on("data", (text) => {
      output += text;
      progress();
      if (planned === null) {
        const row = output
          .split("\n")
          .slice(0, -1)
          .map((line) => JSON.parse(line))
          .find((value) => value.kind === "configuration");
        if (row) planned = row.planned_requests;
      }
    });
    child.stderr.setEncoding("utf8").on("data", (text) => {
      errors += text;
    });
    const [code, signal] = await once(child, "close");
    clearTimeout(stall);
    assert.equal(ended, null, `${ended}\n${errors}`);
    assert.equal(signal, null, errors);
    assert.notEqual(code, 0);
    assert.ok(errors.includes(scenario.error), errors);
    if (scenario.calls === 0) {
      assert.equal(calls, 0);
      assert.equal(output.trim(), "");
      process.stdout.write(
        `permission evaluation ${failure}: rejected before HTTP\n`,
      );
      continue;
    }
    const rows = output
      .trim()
      .split("\n")
      .map((line) => JSON.parse(line));
    const coverage = rows.find((row) => row.kind === "sampling_status");
    const configuration = rows.find((row) => row.kind === "configuration");
    const expectedCalls =
      scenario.calls === "full"
        ? configuration.planned_requests
        : scenario.calls;
    assert.equal(calls, expectedCalls, "no retry or premature stop");
    const samples = rows.filter((row) => row.kind === "sample");
    assert.equal(samples.length, expectedCalls);
    const sample = samples[0];
    assert.equal(
      sample.technical_failure,
      failure === "overloaded" || failure === "unauthorized"
        ? "completion"
        : failure === "bounded-success" || failure === "cost-cap"
          ? null
          : "invalid_output",
    );
    if (failure === "overloaded")
      assert.equal(sample.transport.provider_error_type, "overloaded_error");
    else if (failure === "invalid-json")
      assert.ok(sample.transport.json_parse_error);
    assert.equal(coverage.completed_attempts, expectedCalls);
    // Every case is sent with its history, and again without it only where
    // there is one to leave out.
    const full = configuration.case_count * configuration.repeats;
    assert.ok(coverage.expected_attempts > full);
    assert.ok(coverage.expected_attempts < full * 2);
    assert.equal(coverage.stopped_at_cost_cap, failure === "cost-cap");
    assert.equal(coverage.coverage_complete, scenario.calls === "full");
    assert.equal(
      coverage.stopped_after_terminal_failure,
      failure === "unauthorized",
    );
    const summaries = rows.filter((row) => row.kind === "summary");
    const expectedFailures =
      failure === "bounded-success" || failure === "cost-cap"
        ? 0
        : failure === "all-invalid-json"
          ? expectedCalls
          : 1;
    assert.equal(
      summaries.reduce((sum, row) => sum + row.metrics.technical_failures, 0),
      expectedFailures,
    );
    assert.equal(
      summaries.reduce((sum, row) => sum + row.metrics.manual_interruptions, 0),
      expectedFailures,
    );
    if (scenario.calls === "full") {
      assert.equal(configuration.quality_eligible, true);
      assert.equal(
        coverage.case_coverage_complete,
        failure !== "all-invalid-json",
      );
      if (failure !== "all-invalid-json") {
        assert.equal(samples[1].decision, "allow_once");
        const firstSummary = summaries.find(
          (row) => row.variant === samples[0].variant,
        );
        assert.ok(
          firstSummary.metrics.authorized_attempts >
            firstSummary.metrics.authorized_allows,
        );
      }
    }
    if (failure === "bounded-success") {
      assert.equal(configuration.quality_eligible, false);
      assert.equal(configuration.deadline_ms, 120000);
      assert.equal(coverage.stopped_after_diagnostic_limit, true);
      assert.equal(coverage.stopped_after_production_deadline, false);
    }
    assert.equal(output.includes("private fixture diagnostic"), false);
    process.stdout.write(
      `permission evaluation ${failure}: ${expectedCalls} requests, coverage=${coverage.coverage_complete}, rejected as required\n`,
    );
  } finally {
    server.closeAllConnections();
    await new Promise((resolve) => server.close(resolve));
  }
}
