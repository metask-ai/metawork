export type RechargeConversation = {
  taskId: string;
  accountId: string;
  securityEpoch: string;
};

/** Navigation only. Attention is never evidence of payment or account balance. */
export function createConversationRechargeReturn() {
  let source: RechargeConversation | null = null;
  let attempt: { accepted: boolean; left: boolean } | null = null;
  let attention = true;
  const take = () => {
    if (!source || !attempt?.accepted || !attempt.left || !attention)
      return null;
    const result = source;
    source = null;
    attempt = null;
    return result;
  };
  return {
    source: () => source,
    begin(value: RechargeConversation) {
      source = value;
      attempt = null;
    },
    cancel() {
      source = null;
      attempt = null;
    },
    startCheckout() {
      if (!source) return null;
      attempt = { accepted: false, left: !attention };
      return attempt;
    },
    settle(token: object | null, accepted: boolean) {
      if (!token || token !== attempt) return null;
      if (!accepted) {
        attempt = null;
        return null;
      }
      attempt!.accepted = true;
      return take();
    },
    observeAttention(value: boolean) {
      attention = value;
      if (attempt && !value) attempt.left = true;
      return take();
    },
  };
}
