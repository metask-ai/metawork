import membershipMarkUrl from "../../../../assets/brand/logo-ui-symbol.svg?url";
import { useRef, useState, type ReactNode, type Ref } from "react";
import { Input } from "../../components/ui/input.tsx";
import { Button } from "../../components/ui/button.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";
import {
  customRechargeAmount,
  rechargeAmounts,
  rechargePackages,
  vipTiers,
} from "./recharge-catalog.ts";

export function RechargeMembership({
  authenticated,
  disabled,
  loginAvailable,
  onLogin,
  onCheckout,
  headingRef,
  feedback,
  currentVipLevel = null,
  membershipExample = false,
  firstTopUpEligible = false,
}: {
  authenticated: boolean;
  disabled: boolean;
  loginAvailable: boolean;
  onLogin: () => void;
  onCheckout: () => void;
  headingRef?: Ref<HTMLHeadingElement>;
  feedback?: ReactNode;
  currentVipLevel?: number | "standard" | null;
  membershipExample?: boolean;
  firstTopUpEligible?: boolean;
}) {
  const { t, locale } = useI18n();
  const showFirstOffer = authenticated && firstTopUpEligible;
  const [customOpen, setCustomOpen] = useState(false);
  const [customAmount, setCustomAmount] = useState("");
  const custom = customRechargeAmount(customAmount);
  const [selected, setSelected] = useState<
    (typeof rechargePackages)[number] | null
  >(null);
  const isStandard = authenticated && currentVipLevel === "standard";
  const currentTier = authenticated
    ? vipTiers.find((tier) => tier.level === currentVipLevel)
    : undefined;
  const [browsedLevel, setBrowsedLevel] = useState<number | null>(null);
  const viewedTier =
    vipTiers.find((tier) => tier.level === browsedLevel) ??
    currentTier ??
    vipTiers[0];
  const nextTier =
    currentTier && viewedTier.level === currentTier.level
      ? vipTiers.find((tier) => tier.level === currentTier.level + 1)
      : undefined;
  const benefitFields = [
    {
      label: "membership.concurrency",
      value: viewedTier.concurrency,
      unit: "",
    },
    {
      label: "membership.storage",
      value: viewedTier.storageGb,
      unit: "GB",
    },
    { label: "membership.skills", value: viewedTier.skills, unit: "" },
    { label: "membership.connectors", value: viewedTier.connectors, unit: "" },
  ] as const;
  const opener = useRef<HTMLButtonElement | null>(null);
  const number = (value: number) =>
    value.toLocaleString(locale === "en-US" ? "en-US" : "zh-CN");
  const price = (minor: number) => `¥${number(minor / 100)}`;
  const amounts = selected ? rechargeAmounts(selected) : null;
  return (
    <section
      className="settings-section membership-page"
      id="settings-billing"
      aria-labelledby="membership-title"
    >
      <div className="settings-section-heading">
        <h2 id="membership-title" ref={headingRef} tabIndex={-1}>
          {t("membership.title")}
        </h2>
      </div>
      <section
        className="membership-status"
        aria-labelledby="membership-status-title"
      >
        <div className="membership-status-cover">
          <img
            className="membership-status-art"
            src={membershipMarkUrl}
            alt=""
            aria-hidden="true"
          />
          <div className="membership-status-header">
            <div>
              <span id="membership-status-title">
                {t("membership.current_tier")}
              </span>
              <h3>
                {currentTier
                  ? `VIP${currentTier.level}`
                  : t(
                      isStandard
                        ? "membership.standard_user"
                        : "membership.tier_unknown",
                    )}
              </h3>
            </div>
            {membershipExample && (
              <span className="membership-example">
                {t("membership.example")}
              </span>
            )}
          </div>
          {isStandard && showFirstOffer && (
            <span className="membership-new-offer">
              {t("membership.first_double")}
            </span>
          )}
          {(!isStandard || browsedLevel !== null) && (
            <div
              className="membership-levels"
              role="group"
              aria-label={t("membership.levels")}
            >
              {vipTiers.map((tier) => (
                <button
                  key={tier.level}
                  type="button"
                  aria-pressed={viewedTier.level === tier.level}
                  data-current={currentTier?.level === tier.level || undefined}
                  onClick={() => setBrowsedLevel(tier.level)}
                >
                  <strong>VIP{tier.level}</strong>
                  {currentTier?.level === tier.level && (
                    <span>{t("membership.current")}</span>
                  )}
                </button>
              ))}
            </div>
          )}
        </div>
        {isStandard && browsedLevel === null ? (
          <div className="membership-standard-intro">
            <span>{t("membership.growth_hint")}</span>
            <button type="button" onClick={() => setBrowsedLevel(0)}>
              {t("membership.view_membership")}
              <span aria-hidden="true"> →</span>
            </button>
          </div>
        ) : (
          <div className="membership-benefit-panel" key={viewedTier.level}>
            <div className="membership-tier-heading">
              <strong>
                {currentTier?.level === viewedTier.level
                  ? t("membership.current_benefits")
                  : t("membership.tier_benefits", {
                      level: `VIP${viewedTier.level}`,
                    })}
              </strong>
              {viewedTier.level !== currentTier?.level && (
                <span>
                  {t("membership.threshold")}{" "}
                  {price(viewedTier.thresholdCny * 100)}
                </span>
              )}
            </div>
            <dl className="membership-tier-benefits">
              {benefitFields.map((field) => (
                <div key={field.label}>
                  <dt>{t(field.label)}</dt>
                  <dd>
                    {number(field.value)}
                    {field.unit && <small> {field.unit}</small>}
                  </dd>
                </div>
              ))}
            </dl>
            {nextTier && (
              <div className="membership-next-tier">
                <div>
                  <span>{t("membership.next_tier")}</span>
                  <strong>VIP{nextTier.level}</strong>
                </div>
                <p>
                  {t("membership.next_capacity", {
                    tasks: number(nextTier.concurrency),
                    storage: number(nextTier.storageGb),
                  })}
                </p>
                <button
                  type="button"
                  aria-label={t("membership.view_tier", {
                    level: `VIP${nextTier.level}`,
                  })}
                  onClick={() => setBrowsedLevel(nextTier.level)}
                >
                  {t("membership.view_benefits")}
                  <span aria-hidden="true"> →</span>
                </button>
              </div>
            )}
            {viewedTier.advanced && (
              <p className="membership-tier-advanced">
                <Icon name="check" />
                {t("membership.advanced")} · {t("membership.advanced_note")}
              </p>
            )}
          </div>
        )}
      </section>
      <section aria-labelledby="membership-recharge-title">
        <div className="membership-section-heading">
          <h3 id="membership-recharge-title">{t("membership.recharge")}</h3>
          <div className="membership-recharge-actions">
            <Button
              variant="secondary"
              size="sm"
              aria-haspopup="dialog"
              onClick={(event) => {
                opener.current = event.currentTarget;
                setSelected(null);
                setCustomAmount("");
                setCustomOpen(true);
              }}
            >
              {t("membership.custom_buy")}
            </Button>
            {showFirstOffer && (
              <span className="membership-offer-chip">
                {t("membership.first_double")}
              </span>
            )}
          </div>
        </div>
        <div className="membership-packages">
          {rechargePackages.map((item) => {
            const totals = rechargeAmounts(item);
            return (
              <article className="membership-package" key={item.cnyMinor}>
                <h4>{price(item.cnyMinor)}</h4>
                <div className="membership-credit-amount">
                  <span>{t("membership.arrival")}</span>
                  <p className="membership-credits">
                    <strong>
                      {number(showFirstOffer ? totals.first : totals.repeat)}
                    </strong>
                    <span>U</span>
                  </p>
                </div>
                <p className="membership-repeat">
                  {(showFirstOffer || item.repeatBonus > 0) &&
                    t("membership.included_bonus", {
                      amount: number(
                        showFirstOffer ? item.credits : item.repeatBonus,
                      ),
                    })}
                </p>
                <Button
                  variant="secondary"
                  aria-haspopup="dialog"
                  aria-label={t("membership.choose_amount", {
                    amount: price(item.cnyMinor),
                  })}
                  onClick={(event) => {
                    opener.current = event.currentTarget;
                    setCustomOpen(false);
                    setSelected(item);
                  }}
                >
                  {t("membership.recharge_action")}
                </Button>
              </article>
            );
          })}
        </div>
        {showFirstOffer && (
          <p className="membership-offer-note">{t("membership.offer_note")}</p>
        )}
      </section>
      <section aria-label={t("membership.vip")} className="membership-vip">
        <details className="membership-comparison">
          <summary>
            {t("membership.compare")}
            <Icon name="chevron" />
          </summary>
          <div
            className="membership-table-scroll"
            tabIndex={0}
            role="region"
            aria-label={t("membership.vip")}
          >
            <table className="membership-table">
              <thead>
                <tr>
                  <th scope="col">{t("membership.benefit")}</th>
                  {vipTiers.map((tier) => (
                    <th scope="col" key={tier.level}>
                      VIP{tier.level}
                    </th>
                  ))}
                </tr>
              </thead>
              <tbody>
                <tr>
                  <th scope="row">{t("membership.threshold")}</th>
                  {vipTiers.map((tier) => (
                    <td key={tier.level}>{price(tier.thresholdCny * 100)}</td>
                  ))}
                </tr>
                <tr>
                  <th scope="row">{t("membership.concurrency")}</th>
                  {vipTiers.map((tier) => (
                    <td key={tier.level}>{number(tier.concurrency)}</td>
                  ))}
                </tr>
                <tr>
                  <th scope="row">{t("membership.storage")}</th>
                  {vipTiers.map((tier) => (
                    <td key={tier.level}>{number(tier.storageGb)} GB</td>
                  ))}
                </tr>
                <tr>
                  <th scope="row">{t("membership.skills")}</th>
                  {vipTiers.map((tier) => (
                    <td key={tier.level}>{number(tier.skills)}</td>
                  ))}
                </tr>
                <tr>
                  <th scope="row">{t("membership.connectors")}</th>
                  {vipTiers.map((tier) => (
                    <td key={tier.level}>{number(tier.connectors)}</td>
                  ))}
                </tr>
                <tr>
                  <th scope="row">{t("membership.advanced")}</th>
                  {vipTiers.map((tier) => (
                    <td key={tier.level}>
                      {tier.advanced ? (
                        <span className="membership-enabled">
                          <Icon name="check" />
                          {t("membership.available")}
                        </span>
                      ) : (
                        "—"
                      )}
                    </td>
                  ))}
                </tr>
              </tbody>
            </table>
          </div>
          <p className="membership-offer-note">
            {t("membership.advanced_note")}
          </p>
        </details>
      </section>
      {!selected && !customOpen && feedback}
      <Dialog.Root
        open={selected !== null || customOpen}
        onOpenChange={(open) => {
          if (!open) {
            setSelected(null);
            setCustomOpen(false);
          }
        }}
      >
        <Dialog.Portal>
          <Dialog.Backdrop />
          <Dialog.Popup className="membership-checkout" finalFocus={opener}>
            <div className="membership-dialog-header">
              <Dialog.Title>
                {t(
                  customOpen
                    ? "membership.custom_buy"
                    : "membership.checkout_title",
                )}
              </Dialog.Title>
              <Dialog.Close
                className="membership-close"
                aria-label={t("common.close")}
              >
                <Icon name="close" />
              </Dialog.Close>
            </div>
            <Dialog.Description>
              {t(
                customOpen
                  ? "membership.custom_description"
                  : "membership.checkout_description",
              )}
            </Dialog.Description>
            {customOpen && (
              <div className="membership-custom-form">
                <label htmlFor="membership-custom-amount">
                  {t("membership.custom_amount")}
                </label>
                <div className="membership-custom-input">
                  <span aria-hidden="true">¥</span>
                  <Input
                    id="membership-custom-amount"
                    inputMode="decimal"
                    autoFocus
                    value={customAmount}
                    placeholder={t("membership.custom_placeholder")}
                    aria-invalid={customAmount !== "" && !custom}
                    aria-describedby="membership-custom-hint"
                    onChange={(event) => setCustomAmount(event.target.value)}
                  />
                </div>
                <p
                  id="membership-custom-hint"
                  className="membership-offer-note"
                >
                  {t(
                    customAmount !== "" && !custom
                      ? "membership.custom_invalid"
                      : "membership.custom_rate",
                  )}
                </p>
                <dl className="membership-order-details">
                  <div>
                    <dt>{t("membership.arrival")}</dt>
                    <dd>{custom ? number(custom.credits) : "—"} U</dd>
                  </div>
                  <div>
                    <dt>{t("membership.bonus_label")}</dt>
                    <dd>0 U</dd>
                  </div>
                </dl>
              </div>
            )}
            {selected && amounts && (
              <>
                <div className="membership-order-price">
                  {price(selected.cnyMinor)}
                </div>
                <dl className="membership-order-details">
                  <div>
                    <dt>{t("membership.base_label")}</dt>
                    <dd>{number(selected.credits)} U</dd>
                  </div>
                  <div>
                    <dt>{t("membership.bonus_label")}</dt>
                    <dd>
                      {number(
                        showFirstOffer
                          ? selected.credits
                          : selected.repeatBonus,
                      )}{" "}
                      U
                    </dd>
                  </div>
                  <div>
                    <dt>{t("membership.arrival")}</dt>
                    <dd>
                      {number(showFirstOffer ? amounts.first : amounts.repeat)}{" "}
                      U
                    </dd>
                  </div>
                </dl>
              </>
            )}
            <p className="membership-offer-note">
              {t(
                customOpen
                  ? "membership.custom_checkout_note"
                  : "membership.checkout_note",
              )}
            </p>
            {feedback}
            <div className="membership-dialog-actions">
              <Dialog.Close render={<Button variant="secondary" />}>
                {t("common.cancel")}
              </Dialog.Close>
              <Button
                disabled={
                  disabled ||
                  (customOpen && !custom) ||
                  (!authenticated && !loginAvailable)
                }
                onClick={() => {
                  if (authenticated) onCheckout();
                  else onLogin();
                }}
              >
                <Icon name={authenticated ? "external-link" : "account"} />
                {t(
                  authenticated
                    ? "membership.open_checkout"
                    : "membership.login",
                )}
              </Button>
            </div>
          </Dialog.Popup>
        </Dialog.Portal>
      </Dialog.Root>
    </section>
  );
}
