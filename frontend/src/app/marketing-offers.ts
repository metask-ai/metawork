import type { I18nValue } from "../i18n/context.ts";
import type { MarketingOffers } from "../features/marketing/MarketingCard.tsx";
import {
  rechargePackages,
  rechargeAmounts,
  vipTiers,
} from "../features/settings/recharge-catalog.ts";
import { invitationRewardU } from "../features/settings/invitation-terms.ts";

export function marketingOffers(
  t: I18nValue["t"],
  locale: I18nValue["locale"],
): MarketingOffers {
  const number = (value: number) =>
    value.toLocaleString(locale === "en-US" ? "en-US" : "zh-CN");
  const first = rechargePackages[0];
  const repeat = rechargePackages[3];
  const upgrade = vipTiers[3];
  return {
    new: {
      audience: t("marketing.new_title"),
      title: t("marketing.new_title"),
      description: t("marketing.new_body", {
        price: number(first.cnyMinor / 100),
        amount: number(rechargeAmounts(first).first),
      }),
      cta: t("marketing.top_up_now"),
    },
    repeat: {
      audience: t("marketing.repeat_title"),
      title: t("marketing.repeat_title"),
      description: t("marketing.repeat_body", {
        price: number(repeat.cnyMinor / 100),
        amount: number(rechargeAmounts(repeat).repeat),
        bonus: number(repeat.repeatBonus),
      }),
      cta: t("account.membership.top_up"),
    },
    upgrade: {
      audience: t("marketing.upgrade_title"),
      title: t("marketing.upgrade_title"),
      description: t("marketing.upgrade_body", {
        level: upgrade.level,
        storage: upgrade.storageGb,
        tasks: upgrade.concurrency,
      }),
      cta: t("account.membership.view_tier"),
    },
    invite: {
      audience: t("marketing.invite_title", { reward: invitationRewardU }),
      title: t("marketing.invite_title", { reward: invitationRewardU }),
      description: t("marketing.invite_body", { reward: invitationRewardU }),
      cta: t("marketing.invite"),
    },
  };
}
