import { useCallback, useMemo, useState } from "react";

import type { ModelRef } from "../../../contracts/contracts.ts";
import type { BridgeClient } from "../../../services/client.ts";
import { useHostRead } from "../../../services/react/host-read.ts";
import { useHostClient } from "../../../services/react/host.tsx";
import type { ModelLoadState } from "../ModelPresentation.tsx";
import type { ModelSelectorOption } from "../ModelSelector.tsx";

type ModelLoadHost = Pick<BridgeClient, "models">;
type Option = ModelSelectorOption & { modelRef: ModelRef };

const isMetask = (option: Option) => option.modelRef.sourceId === "metask";

/**
 * How busy the Metask models are, for the model menu while it shows. Each
 * opening asks once; what an earlier opening or another account got is never
 * shown. It is advice alone: a read that failed only says so in the details.
 * From the first frame every Metask model carries a load, so the menu has its
 * place ready before the answer; without a Metask account or model nothing is
 * asked and no model carries one.
 */
export function useModelLoad(options: Option[], accountId: string) {
  const client: ModelLoadHost = useHostClient();
  const [menu, setMenu] = useState({ opening: 0, shown: false });
  const onMenuShownChange = useCallback(
    (shown: boolean) =>
      setMenu(({ opening }) => ({ opening: opening + Number(shown), shown })),
    [],
  );
  const asked = menu.shown && accountId !== "" && options.some(isMetask);
  const { data, pending } = useHostRead({
    key: asked ? JSON.stringify([menu.opening, accountId]) : null,
    read: ({ generation }) => client.models.readLoad(generation),
  });
  const withLoad = useMemo<ModelSelectorOption[]>(() => {
    if (!asked) return options;
    const levels =
      data?.state === "ready"
        ? new Map(data.models.map(({ modelId, level }) => [modelId, level]))
        : null;
    const loadOf = (modelId: string): ModelLoadState =>
      pending
        ? "pending"
        : levels
          ? (levels.get(modelId) ?? "unknown")
          : "failed";
    return options.map((option) =>
      isMetask(option)
        ? {
            ...option,
            presentation: {
              ...option.presentation,
              load: loadOf(option.modelRef.modelId),
            },
          }
        : option,
    );
  }, [asked, options, pending, data]);
  return { options: withLoad, onMenuShownChange };
}
