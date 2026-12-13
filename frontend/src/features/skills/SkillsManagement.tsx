import type { ReactNode } from "react";
import type {
  SkillCatalogView,
  SkillManagementView,
} from "../../contracts/contracts.ts";
import { useHostSession } from "../../services/react/host.tsx";
import { useStore } from "../../stores/react/use-store.ts";
import { snapshotStore } from "../../stores/snapshot.ts";
import { SkillReadFailure } from "./SkillReadFailure.tsx";
import { SkillsPage, type SkillUseResult } from "./SkillsPage.tsx";
import {
  useSkillManagementCommands,
  useSkillScope,
  type SkillCatalogRefresh,
} from "./hooks.ts";

type Asset = SkillManagementView["assets"][number];

/**
 * The Skills page as the app mounts it: the committed snapshot, the
 * session, the management scope read and the Host commands. The app hands
 * in what the plugin pages share (their navigation, loading page and
 * search), whether an overlay covers the page, the catalog refresh it holds
 * across pages, and what using a Skill opens.
 *
 * The page belongs to one connection generation. A new one shows a page of
 * its own, keyed by it, which is what clearing the snapshot at a generation
 * change already did whenever it rendered between the two generations: an
 * open dialog, an import preview and what was in flight go with it. The
 * result of a command the old page sent never reaches it (hooks.ts).
 */
export function SkillsManagement({
  pluginNavigation,
  loading,
  query,
  onQuery,
  covered,
  catalogRefresh,
  onUseSkill,
}: {
  pluginNavigation: ReactNode;
  /** Shown until the committed snapshot has the Skill management view. */
  loading: ReactNode;
  query: string;
  onQuery: (query: string) => void;
  /** An overlay covers the page: the management scope is not read. */
  covered: boolean;
  catalogRefresh: SkillCatalogRefresh;
  /** Puts the Skill in a new Task draft, with the catalog that offers it. */
  onUseSkill: (asset: Asset, catalog: SkillCatalogView) => SkillUseResult;
}) {
  const snapshot = useStore(snapshotStore);
  const { generation, unavailable } = useHostSession();
  const scope = useSkillScope(
    "management",
    snapshot?.capabilities.managementSkillVersion ?? "",
    !unavailable && snapshot !== null && !covered,
  );
  const commands = useSkillManagementCommands();
  if (!snapshot?.skillManagement) return loading;
  return (
    <SkillsPage
      key={generation}
      pluginNavigation={pluginNavigation}
      readFailure={<SkillReadFailure scope={scope} />}
      management={
        scope.view?.management ?? {
          ...snapshot.skillManagement,
          assets: [],
        }
      }
      sourceDiscovery={scope.view?.sourceDiscovery ?? null}
      catalog={scope.catalog}
      query={query}
      refreshRequest={catalogRefresh.request}
      disabled={unavailable}
      onQuery={onQuery}
      onRefresh={() => void catalogRefresh.refresh()}
      onSetEnabled={commands.setEnabled}
      onUseSkill={(asset) => onUseSkill(asset, scope.catalog)}
      onChooseImport={commands.chooseImport}
      onDiscardImport={commands.discardImport}
      onInstall={commands.install}
      onReimport={commands.reimport}
      onUninstall={commands.uninstall}
      onRetry={commands.retry}
      onExport={commands.exportSkill}
      onDetail={commands.detail}
    />
  );
}
