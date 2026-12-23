import { useCallback, useMemo, useRef, useState } from "react";

import type { ModelRef } from "../../../contracts/contracts.ts";
import type { BridgeClient } from "../../../services/client.ts";
import { useHostRead } from "../../../services/react/host-read.ts";
import { useHostClient } from "../../../services/react/host.tsx";
import type { ModelLoadState, ModelMultiplier } from "../ModelPresentation.tsx";
import type { ModelSelectorOption } from "../ModelSelector.tsx";

type ModelMenuHost = Pick<BridgeClient, "models">;
type Option = ModelSelectorOption & { modelRef: ModelRef };

const isMetask = (option: Option) => option.modelRef.sourceId === "metask";

/**
 * What the model menu shows of the Metask models while it is open: how busy
 * each is and its usage multiplier. Each opening asks for both once, apart, so
 * one neither waits for the other nor fails with it. They are advice alone: a
 * read that failed only says so in the details.
 *
 * The load of an earlier opening is never shown. The multipliers are, until
 * the new ones come. Nothing of one account is shown to another.
 *
 * From the first frame every Metask model carries both, so the menu has their
 * places ready before the answers; without a Metask account or model nothing
 * is asked and no model carries any.
 */
export function useModelMenu(options: Option[], accountId: string) {
  const client: ModelMenuHost = useHostClient();
  const [menu, setMenu] = useState({ opening: 0, shown: false });
  const onMenuShownChange = useCallback(
    (shown: boolean) =>
      setMenu(({ opening }) => ({ opening: opening + Number(shown), shown })),
    [],
  );
  const served = accountId !== "" && options.some(isMetask);
  const asked = menu.shown && served;
  const load = useHostRead({
    key: asked ? JSON.stringify([menu.opening, accountId]) : null,
    read: ({ generation }) => client.models.readLoad(generation),
  });
  // The account's key outlives an opening, and with it the last multipliers;
  // each opening is a version of it.
  const readOpening = useRef(0);
  const ratios = useHostRead({
    key: served ? accountId : null,
    version: String(menu.opening),
    read: async ({ generation }) => {
      const { opening, shown } = menu;
      // The account or the connection changed with the menu closed: the next
      // opening asks.
      if (!shown && readOpening.current === opening)
        return { opening, multipliers: null };
      readOpening.current = opening;
      const answer = await client.models
        .readRatios(generation)
        .catch(() => null);
      return {
        opening,
        multipliers:
          answer?.state === "ready"
            ? new Map(
                answer.models.map(({ modelId, ratio }) => [modelId, ratio]),
              )
            : null,
      };
    },
  }).data;
  const shownOptions = useMemo<ModelSelectorOption[]>(() => {
    if (!asked) return options;
    const levels =
      load.data?.state === "ready"
        ? new Map(
            load.data.models.map(({ modelId, level }) => [modelId, level]),
          )
        : null;
    const loadOf = (modelId: string): ModelLoadState =>
      load.pending
        ? "pending"
        : levels
          ? (levels.get(modelId) ?? "unknown")
          : "failed";
    const multiplierOf = (modelId: string): ModelMultiplier =>
      ratios?.multipliers
        ? (ratios.multipliers.get(modelId) ?? "none")
        : ratios?.opening === menu.opening
          ? "failed"
          : "pending";
    return options.map((option) =>
      isMetask(option)
        ? {
            ...option,
            presentation: {
              ...option.presentation,
              load: loadOf(option.modelRef.modelId),
              multiplier: multiplierOf(option.modelRef.modelId),
            },
          }
        : option,
    );
  }, [asked, options, load.pending, load.data, ratios, menu.opening]);
  return { options: shownOptions, onMenuShownChange };
}
