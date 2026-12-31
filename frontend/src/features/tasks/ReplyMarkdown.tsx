import type { ComponentProps } from "react";
import {
  Markdown,
  type MarkdownReference,
  type UnavailableReference,
} from "../../components/ai/index.ts";
import { useOpenFileMenu, type MenuFile } from "../../components/FileMenu.tsx";

/** A file the text of a reply links to. */
export type ReplyReference = Omit<MarkdownReference, "onMenu"> & {
  file: MenuFile;
};
export type ReplyFileLink = ReplyReference | UnavailableReference;
export type ReplyLocalLinks = (destination: string) => ReplyFileLink;

/** The text of a reply, whose file links open the menu of their file. */
export function ReplyMarkdown({
  references,
  localLinks,
  ...props
}: Omit<ComponentProps<typeof Markdown>, "references" | "localLinks"> & {
  references?: ReadonlyMap<string, ReplyFileLink>;
  localLinks?: ReplyLocalLinks;
}) {
  const openMenu = useOpenFileMenu();
  function withMenu(link: ReplyFileLink) {
    if ("unavailable" in link) return link;
    const { file, ...reference } = link;
    return {
      ...reference,
      onMenu: openMenu
        ? (event: Parameters<typeof openMenu>[1]) => openMenu(file, event)
        : undefined,
    };
  }
  return (
    <Markdown
      typedLines
      {...props}
      references={
        references &&
        new Map(
          [...references].map(([text, reference]) => [
            text,
            withMenu(reference),
          ]),
        )
      }
      localLinks={
        localLinks && ((destination) => withMenu(localLinks(destination)))
      }
    />
  );
}
