// Customer-facing terms from the product pricing workbook dated 2026-12-08.
// Reference display only: checkout owns eligibility, orders and final amounts.
export const rechargePackages = [
  { cnyMinor: 990, credits: 99, repeatBonus: 0 },
  { cnyMinor: 6800, credits: 680, repeatBonus: 50 },
  { cnyMinor: 9900, credits: 990, repeatBonus: 100 },
  { cnyMinor: 29900, credits: 2990, repeatBonus: 400 },
  { cnyMinor: 69900, credits: 6990, repeatBonus: 1000 },
  { cnyMinor: 299900, credits: 29990, repeatBonus: 5000 },
] as const;

export const vipTiers = [
  {
    level: 0,
    thresholdCny: 60,
    concurrency: 1,
    storageGb: 0.1,
    skills: 3,
    connectors: 1,
    advanced: false,
  },
  {
    level: 1,
    thresholdCny: 600,
    concurrency: 2,
    storageGb: 1,
    skills: 10,
    connectors: 3,
    advanced: false,
  },
  {
    level: 2,
    thresholdCny: 1080,
    concurrency: 3,
    storageGb: 5,
    skills: 30,
    connectors: 5,
    advanced: false,
  },
  {
    level: 3,
    thresholdCny: 3000,
    concurrency: 5,
    storageGb: 20,
    skills: 100,
    connectors: 10,
    advanced: true,
  },
  {
    level: 4,
    thresholdCny: 12000,
    concurrency: 10,
    storageGb: 30,
    skills: 300,
    connectors: 20,
    advanced: true,
  },
  {
    level: 5,
    thresholdCny: 60000,
    concurrency: 50,
    storageGb: 50,
    skills: 1000,
    connectors: 50,
    advanced: true,
  },
] as const;

export function rechargeAmounts(item: (typeof rechargePackages)[number]) {
  return { first: item.credits * 2, repeat: item.credits + item.repeatBonus };
}

export function customRechargeAmount(value: string) {
  const text = value.trim();
  if (!/^\d+(?:\.\d{1,2})?$/.test(text)) return null;
  const [whole, fraction = ""] = text.split(".");
  const cnyMinor = Number(whole) * 100 + Number(fraction.padEnd(2, "0"));
  if (!Number.isSafeInteger(cnyMinor) || cnyMinor <= 0) return null;
  return { cnyMinor, credits: cnyMinor / 10, bonus: 0 };
}
