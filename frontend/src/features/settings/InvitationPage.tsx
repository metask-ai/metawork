import { invitationRewardU } from "./invitation-terms.ts";
import { useState, type Ref } from "react";
import { Gift, Users, Copy, Check, ArrowRight } from "lucide-react";
import { Button } from "../../components/ui/button.tsx";
import { writePlainClipboard } from "../../platform/clipboard.ts";
import { useI18n } from "../../i18n/context.ts";

export type InvitationData = {
  code: string;
  url: string;
  invited: number;
  rewardU: number;
  rewards: { id: string; date: string; amountU: number }[];
};

export function InvitationPage({
  authenticated,
  disabled,
  loginAvailable,
  onLogin,
  headingRef,
  data,
}: {
  authenticated: boolean;
  disabled: boolean;
  loginAvailable: boolean;
  onLogin: () => void;
  headingRef?: Ref<HTMLHeadingElement>;
  data?: InvitationData;
}) {
  const { t, locale } = useI18n();
  const [copyStatus, setCopyStatus] = useState<
    "link" | "code" | "failed" | null
  >(null);
  const available = authenticated ? data : undefined;
  async function copy(kind: "link" | "code") {
    if (!available || disabled) return;
    try {
      await writePlainClipboard(
        kind === "link" ? available.url : available.code,
      );
      setCopyStatus(kind);
    } catch {
      setCopyStatus("failed");
    }
  }
  return (
    <section
      className="invitation-page"
      id="settings-invitations"
      aria-labelledby="invitation-title"
    >
      <div className="settings-section-heading">
        <h2 id="invitation-title" ref={headingRef} tabIndex={-1}>
          {t("invitation.title")}
        </h2>
      </div>
      <div className="invitation-hero">
        <div>
          <span className="invitation-eyebrow">
            <Gift size={16} aria-hidden="true" />
            {t("invitation.eyebrow")}
          </span>
          <h3>{t("invitation.headline")}</h3>
          <p>{t("invitation.description", { reward: invitationRewardU })}</p>
        </div>
        <div
          className="invitation-reward"
          aria-label={t("invitation.reward_value", {
            reward: invitationRewardU,
          })}
        >
          <strong>{invitationRewardU}</strong>
          <span>U</span>
          <small>{t("invitation.bonus")}</small>
        </div>
      </div>
      <div className="invitation-top">
        <section
          className="invitation-share"
          aria-labelledby="invitation-share-title"
        >
          <h3 id="invitation-share-title">{t("invitation.share_title")}</h3>
          <div className="invitation-code-row">
            <div>
              <label htmlFor="invitation-code">{t("invitation.code")}</label>
              <input
                id="invitation-code"
                readOnly
                value={available?.code ?? ""}
                placeholder="— — — — — —"
                onFocus={(e) => e.currentTarget.select()}
              />
            </div>
            <Button
              variant="secondary"
              disabled={!available || disabled}
              onClick={() => void copy("code")}
            >
              <Copy size={14} aria-hidden="true" />
              {t("invitation.copy_code")}
            </Button>
          </div>
          <label className="invitation-link" htmlFor="invitation-url">
            {t("invitation.link")}
            <input
              id="invitation-url"
              readOnly
              value={available?.url ?? ""}
              placeholder={t(
                authenticated ? "invitation.unsynced" : "invitation.login_hint",
              )}
              onFocus={(e) => e.currentTarget.select()}
            />
          </label>
          {!authenticated ? (
            <Button disabled={disabled || !loginAvailable} onClick={onLogin}>
              {t("invitation.login")}
            </Button>
          ) : (
            <Button
              disabled={!available || disabled}
              onClick={() => void copy("link")}
            >
              <Copy size={14} aria-hidden="true" />
              {t("invitation.copy_link")}
            </Button>
          )}
          <p className="invitation-copy-status" role="status">
            {copyStatus
              ? t(
                  copyStatus === "failed"
                    ? "invitation.copy_failed"
                    : copyStatus === "link"
                      ? "invitation.link_copied"
                      : "invitation.code_copied",
                )
              : ""}
          </p>
        </section>
        <section
          className="invitation-rules"
          aria-labelledby="invitation-rules-title"
        >
          <h3 id="invitation-rules-title">{t("invitation.rules")}</h3>
          <ol>
            {(["share", "register", "reward"] as const).map((step, index) => (
              <li key={step}>
                <span className="invitation-step">{index + 1}</span>
                <div>
                  <h4>
                    {t(`invitation.step_${step}`, {
                      reward: invitationRewardU,
                    })}
                  </h4>
                  <p>{t(`invitation.step_${step}_body`)}</p>
                </div>
                {index < 2 && <ArrowRight size={13} aria-hidden="true" />}
              </li>
            ))}
          </ol>
        </section>
      </div>
      <dl className="invitation-summary" aria-label={t("invitation.summary")}>
        <div>
          <dt>
            <Users size={16} aria-hidden="true" />
            {t("invitation.invited")}
          </dt>
          <dd>
            {available?.invited ?? "—"}
            <span>{t("invitation.people")}</span>
          </dd>
        </div>
        <div>
          <dt>
            <Gift size={16} aria-hidden="true" />
            {t("invitation.total_reward")}
          </dt>
          <dd>
            {available ? available.rewardU.toLocaleString(locale) : "—"}
            <span>U</span>
          </dd>
        </div>
      </dl>
      <section
        className="invitation-records"
        aria-labelledby="invitation-records-title"
      >
        <h3 id="invitation-records-title">{t("invitation.records")}</h3>
        <div className="invitation-table-scroll">
          <table>
            <thead>
              <tr>
                <th scope="col">{t("invitation.time")}</th>
                <th scope="col">{t("invitation.reward_column")}</th>
                <th scope="col">{t("invitation.status")}</th>
              </tr>
            </thead>
            <tbody>
              {available?.rewards.length ? (
                available.rewards.map((reward) => (
                  <tr key={reward.id}>
                    <td>
                      <time dateTime={reward.date}>
                        {new Date(reward.date).toLocaleDateString(locale, {
                          timeZone: "Asia/Shanghai",
                        })}
                      </time>
                    </td>
                    <td>+{reward.amountU.toLocaleString(locale)} U</td>
                    <td>
                      <span className="invitation-record-status">
                        <Check size={13} aria-hidden="true" />
                        {t("invitation.credited")}
                      </span>
                    </td>
                  </tr>
                ))
              ) : (
                <tr>
                  <td colSpan={3} className="invitation-empty">
                    {t(
                      available
                        ? "invitation.empty"
                        : "invitation.records_unsynced",
                    )}
                  </td>
                </tr>
              )}
            </tbody>
          </table>
        </div>
      </section>
    </section>
  );
}
