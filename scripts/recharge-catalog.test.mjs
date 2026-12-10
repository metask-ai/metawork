import assert from "node:assert/strict";
import test from "node:test";
import {
  customRechargeAmount,
  rechargeAmounts,
  rechargePackages,
  vipTiers,
} from "../frontend/src/features/settings/recharge-catalog.ts";

test("Recharge quotes match the approved 2026-12-08 customer-facing workbook rows", () => {
  assert.deepEqual(
    rechargePackages.map((item) => item.cnyMinor),
    [990, 6800, 9900, 29900, 69900, 299900],
  );
  assert.deepEqual(
    rechargePackages.map((item) => rechargeAmounts(item).first),
    [198, 1360, 1980, 5980, 13980, 59980],
  );
  assert.deepEqual(
    rechargePackages.map((item) => rechargeAmounts(item).repeat),
    [99, 730, 1090, 3390, 7990, 34990],
  );
  for (const item of rechargePackages)
    assert.equal(item.cnyMinor, item.credits * 10);
});
test("VIP displays the six-month thresholds and confirmed resource entitlements", () => {
  assert.deepEqual(
    vipTiers.map((tier) => tier.thresholdCny),
    [60, 600, 1080, 3000, 12000, 60000],
  );
  assert.deepEqual(
    vipTiers.map((tier) => tier.concurrency),
    [1, 2, 3, 5, 10, 50],
  );
  assert.deepEqual(
    vipTiers.map((tier) => tier.storageGb),
    [0.1, 1, 5, 20, 30, 50],
  );
  assert.deepEqual(
    vipTiers.map((tier) => tier.skills),
    [3, 10, 30, 100, 300, 1000],
  );
  assert.deepEqual(
    vipTiers.map((tier) => tier.connectors),
    [1, 3, 5, 10, 20, 50],
  );
  assert.deepEqual(
    vipTiers.filter((tier) => tier.advanced).map((tier) => tier.level),
    [3, 4, 5],
  );
});

test("Custom recharge quotes only base credit and validates decimal currency", () => {
  assert.deepEqual(customRechargeAmount("68"), {
    cnyMinor: 6800,
    credits: 680,
    bonus: 0,
  });
  assert.deepEqual(customRechargeAmount("12.34"), {
    cnyMinor: 1234,
    credits: 123.4,
    bonus: 0,
  });
  assert.deepEqual(customRechargeAmount("0.01"), {
    cnyMinor: 1,
    credits: 0.1,
    bonus: 0,
  });
  for (const input of [
    "",
    "0",
    "-1",
    "1.234",
    "1e3",
    "Infinity",
    "NaN",
    "1,000",
    "999999999999999999999",
  ])
    assert.equal(customRechargeAmount(input), null, input);
});
