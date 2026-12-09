import assert from "node:assert/strict";
import test from "node:test";
import { modelPresentation } from "../frontend/src/features/composer/model-presentation.ts";

test("official model display hints use exact IDs or names without leaking to custom models", () => {
  const name = "GLM-5.3-Flash";
  const official = modelPresentation({
    selectionId: JSON.stringify(["metask", "opaque-id"]),
    displayName: name,
  });
  assert.ok(official);
  assert.match(official.label, /glm_5_3_flash/);
  assert.equal(
    modelPresentation({
      selectionId: "custom-one",
      displayName: name,
      group: "custom",
    }),
    null,
  );
  assert.equal(
    modelPresentation({
      selectionId: JSON.stringify(["private", "glm-5.3-flash"]),
      displayName: name,
    }),
    null,
  );
  assert.equal(
    modelPresentation({
      selectionId: "unknown",
      displayName: "GLM-5.3-Flash experimental",
    }),
    null,
  );
  assert.equal(
    modelPresentation({ selectionId: "[invalid", displayName: name }),
    null,
  );
});
