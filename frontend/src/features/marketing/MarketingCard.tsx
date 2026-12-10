import { useEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { Gift, X } from "lucide-react";
import { useI18n } from "../../i18n/context.ts";
import "./marketing-card.css";
const campaignOrder = ["new", "repeat", "upgrade", "invite"] as const;
type Campaign = (typeof campaignOrder)[number];
export type MarketingOffers = Record<
  Campaign,
  { audience: string; title: string; description: string; cta: string }
>;
export function MarketingCard({
  onOpenMembership,
  onOpenInvitation,
  hidden = false,
  offers: campaigns,
}: {
  onOpenMembership: () => void;
  onOpenInvitation: () => void;
  hidden?: boolean;
  offers: MarketingOffers;
}) {
  const { t } = useI18n();
  const [audience, setMarketingAudience] = useState<Campaign>("new");
  const [open, setOpen] = useState(true);
  const ctaRef = useRef<HTMLButtonElement>(null);
  const [hovered, setHovered] = useState(false);
  const [focused, setFocused] = useState(false);
  const [visible, setVisible] = useState(
    () => document.visibilityState === "visible",
  );
  useEffect(() => {
    const updateVisibility = () =>
      setVisible(document.visibilityState === "visible");
    document.addEventListener("visibilitychange", updateVisibility);
    return () =>
      document.removeEventListener("visibilitychange", updateVisibility);
  }, []);
  useEffect(() => {
    if (!open || hidden || hovered || focused || !visible) return;
    const order = campaignOrder;
    const timer = setTimeout(
      () =>
        setMarketingAudience(
          order[(order.indexOf(audience) + 1) % order.length],
        ),
      6000,
    );
    return () => clearTimeout(timer);
  }, [audience, open, hidden, hovered, focused, visible]);
  const reopenRef = useRef<HTMLButtonElement>(null);
  const closeRef = useRef<HTMLButtonElement>(null);
  useEffect(() => {
    if (!open) {
      setHovered(false);
      setFocused(false);
      if (!hidden) reopenRef.current?.focus();
    }
  }, [open, hidden]);
  const campaign = campaigns[audience];
  if (hidden) return null;
  return createPortal(
    <>
      <aside
        className="marketing-card"
        data-open={open}
        aria-hidden={!open}
        inert={!open}
        aria-label={t("marketing.label")}
        data-campaign={audience}
        onMouseEnter={() => setHovered(true)}
        onMouseLeave={() => setHovered(false)}
        onFocusCapture={() => setFocused(true)}
        onBlurCapture={(event) => {
          if (!event.currentTarget.contains(event.relatedTarget as Node | null))
            setFocused(false);
        }}
        onKeyDown={(event) => {
          if (event.key === "Escape") {
            event.stopPropagation();
            setOpen(false);
          }
        }}
      >
        <section className="marketing-card-card">
          <button
            ref={closeRef}
            className="marketing-card-close"
            aria-label={t("marketing.close")}
            onClick={() => setOpen(false)}
          >
            <X size={12} />
          </button>
          <div className="marketing-card-copy" key={audience}>
            <h3>{campaign.title}</h3>
            <p>{campaign.description}</p>
          </div>
          <footer>
            <div
              className="marketing-card-variants"
              role="group"
              aria-label={t("marketing.choose")}
            >
              {campaignOrder.map((key) => (
                <button
                  type="button"
                  key={key}
                  aria-label={campaigns[key].audience}
                  aria-pressed={audience === key}
                  onClick={() => setMarketingAudience(key)}
                >
                  <span />
                </button>
              ))}
            </div>
            <button
              ref={ctaRef}
              className="marketing-card-cta"
              onClick={() => {
                if (audience === "invite") {
                  setOpen(false);
                  onOpenInvitation();
                  return;
                }
                setOpen(false);
                onOpenMembership();
              }}
            >
              {campaign.cta}
            </button>
          </footer>
        </section>
      </aside>
      <button
        ref={reopenRef}
        data-open={!open}
        aria-hidden={open}
        inert={open}
        className="marketing-card-reopen"
        onTransitionEnd={(event) => {
          if (event.propertyName === "opacity" && !open) {
            reopenRef.current?.focus();
          }
        }}
        aria-label={t("marketing.reopen")}
        onClick={() => {
          setOpen(true);
          requestAnimationFrame(() => closeRef.current?.focus());
        }}
      >
        <Gift size={18} />
      </button>
    </>,
    document.body,
  );
}
