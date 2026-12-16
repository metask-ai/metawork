import {
  CodeXml,
  FileArchive,
  Files,
  FileText,
  Film,
  Image,
  Presentation,
  Table2,
} from "lucide-react";
import { useId } from "react";
import { HeaderSearchInput } from "../../components/ui/HeaderSearchInput.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";

const categories = {
  document: FileText,
  sheet: Table2,
  slides: Presentation,
  code: CodeXml,
  image: Image,
  video: Film,
  archive: FileArchive,
  other: Files,
};
export type OutputCategory = keyof typeof categories;
export type OutputFilter = {
  query: string;
  category: string;
  expanded: boolean;
};
export const allFiles: OutputFilter = {
  query: "",
  category: "",
  expanded: false,
};

type FilterProps = {
  value: OutputFilter;
  onChange: (filter: OutputFilter) => void;
};

export function OutputSearch({ value, onChange }: FilterProps) {
  const { t } = useI18n();
  return (
    <div
      className="output-search"
      onKeyDown={(event) => {
        if (
          event.key === "Escape" &&
          value.query &&
          !event.nativeEvent.isComposing
        ) {
          event.preventDefault();
          event.stopPropagation();
          onChange({ ...value, query: "" });
        }
      }}
    >
      <HeaderSearchInput
        value={value.query}
        label={t("outputs.search")}
        clearLabel={t("outputs.clear_search")}
        onChange={(query) => onChange({ ...value, query })}
      />
    </div>
  );
}

export function OutputFilters({
  value,
  onChange,
  available,
  searchInHeader,
}: FilterProps & {
  searchInHeader: boolean;
  available: Set<OutputCategory>;
}) {
  const { t } = useI18n();
  const group = useId();
  const types = (Object.keys(categories) as OutputCategory[]).filter((type) =>
    available.has(type),
  );
  const selected = types.find((type) => type === value.category);
  const visible = value.expanded ? types : types.slice(0, 4);
  if (selected && !visible.includes(selected)) visible[3] = selected;
  const toggleLabel = t(
    value.expanded ? "outputs.less_categories" : "outputs.more_categories",
  );
  return (
    <>
      {!searchInHeader && <OutputSearch value={value} onChange={onChange} />}
      {types.length > 1 && (
        <section className="output-categories" aria-labelledby={group}>
          <div className="output-section-title">
            <h3 id={group}>{t("outputs.categories")}</h3>
            {types.length > 4 && (
              <button
                type="button"
                className="output-category-toggle focus-ring"
                aria-label={toggleLabel}
                title={toggleLabel}
                aria-expanded={value.expanded}
                aria-controls={group + "-items"}
                onClick={() =>
                  onChange({ ...value, expanded: !value.expanded })
                }
              >
                <Icon name={value.expanded ? "chevron" : "more"} />
              </button>
            )}
          </div>
          <div
            id={group + "-items"}
            className="output-category-grid"
            data-count={types.length}
          >
            {visible.map((type) => {
              const Glyph = categories[type];
              const active = type === value.category;
              return (
                <button
                  type="button"
                  key={type}
                  className="output-category focus-ring"
                  aria-pressed={active}
                  title={t(`outputs.category.${type}`)}
                  onClick={() =>
                    onChange({ ...value, category: active ? "" : type })
                  }
                >
                  <Glyph aria-hidden="true" size={16} strokeWidth={1.6} />
                  <span>{t(`outputs.category.${type}`)}</span>
                </button>
              );
            })}
          </div>
        </section>
      )}
    </>
  );
}
