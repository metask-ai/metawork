import { useCallback, useEffect, useRef, useState } from "react";
import { AudioPlayer } from "../../components/AudioPlayer.tsx";
import {
  FileMenuScope,
  useFileMenuTrigger,
} from "../../components/FileMenu.tsx";
import { VersionNote } from "../../components/VersionNote.tsx";
import type { FilePreviewPlayback } from "../../contracts/contracts.ts";
import { DescribedFileCard } from "./DescribedFileCard.tsx";
import { fileName } from "./FileCard.tsx";
import { itemSlots, type MediaSlot } from "./media-grid.ts";
import { MediaStatusTile } from "./MediaStatusTile.tsx";
import { playbackId, usePlaybackSource, useVisible } from "./playback.ts";
import {
  menuFile,
  type FileDescriber,
  type FilePreviewLoader,
} from "./reply-files.ts";
import type { ReplyVideoItem } from "./ReplyVideo.tsx";
import { useFileDescription } from "./useFileDescription.ts";

export type ReplyAudioItem = ReplyVideoItem;

type GroupProps = {
  items: ReplyAudioItem[];
  /** The rows in reading order; by default the items in theirs. */
  slots?: readonly MediaSlot[];
  /** What the group stays across new rows; by default its first file. */
  identity?: string;
  load: FilePreviewLoader;
  describe?: FileDescriber;
};

/** What reading a file once said of it; `length` is null where it said none. */
type Reading =
  { state: "played"; length: number | null } | { state: "file" | "failed" };

/**
 * The groups that may hold a file to play from. Whoever is asked to play has
 * the others let theirs go: only one is heard, and a window holds little.
 */
const holders = new Set<() => void>();

/** A file whose length does not show by then does not play. */
const probeTimeoutMs = 15_000;

/**
 * The audio files of a reply, whatever made them: a row each, one above the
 * other, with a turn's calls that have none (yet) among them (`slots`).
 */
export function ReplyAudioGroup(props: GroupProps) {
  if (!props.items.length && !props.slots?.length) return null;
  return (
    <AudioGroup
      key={props.identity ?? JSON.stringify(props.items[0]?.target ?? null)}
      {...props}
    />
  );
}

function AudioGroup({ items, slots: givenSlots, load, describe }: GroupProps) {
  const root = useRef<HTMLDivElement>(null);
  const near = useVisible(root, "240px");
  const ids = items.map(playbackId);
  const slots =
    givenSlots ?? itemSlots(items.map((item) => JSON.stringify(item.target)));
  const [readings, setReadings] = useState<ReadonlyMap<string, Reading>>(
    () => new Map(),
  );
  // The row somebody plays. It stays the one, out of sight too, until it is
  // paused there or something else is played.
  const [chosen, setChosen] = useState<string | null>(null);
  const [playing, setPlaying] = useState(false);
  const [yielded, setYielded] = useState(false);
  const note = useCallback((id: string, reading: Reading) => {
    setReadings((previous) => new Map(previous).set(id, reading));
  }, []);

  // One file is held at a time: the one that plays, else each in turn until
  // its length is known. One alone is then kept, to play at once.
  const unread = near ? ids.find((id) => !readings.has(id)) : undefined;
  const only = ids.length === 1 ? readings.get(ids[0]!) : undefined;
  const alone =
    near && !yielded && only?.state === "played" && only.length !== null
      ? ids[0]
      : undefined;
  const held =
    (chosen !== null && ids.includes(chosen) ? chosen : undefined) ??
    unread ??
    alone;
  const source = usePlaybackSource(
    "audio",
    held ?? "",
    held ? load : undefined,
    held !== undefined && held === chosen,
  );

  const giveWay = useCallback(() => {
    setChosen(null);
    setYielded(true);
  }, []);
  useEffect(() => {
    holders.add(giveWay);
    return () => {
      holders.delete(giveWay);
    };
  }, [giveWay]);
  function choose(id: string) {
    for (const other of holders) if (other !== giveWay) other();
    setYielded(false);
    setChosen(id);
    if (readings.get(id)?.state === "failed")
      note(id, { state: "played", length: null });
  }
  useEffect(() => {
    if (!near && !playing) setChosen(null);
  }, [near, playing]);

  useEffect(() => {
    if (!held || !source.failed) return;
    if (source.asCard) note(held, { state: "file" });
    // Read ahead there was no room for it: it is read once it is played.
    else if (source.crowded && held !== chosen)
      note(held, { state: "played", length: null });
    else note(held, { state: "failed" });
    setChosen((current) => (current === held ? null : current));
  }, [held, chosen, source.failed, source.asCard, source.crowded, note]);
  const reading = held !== undefined && !readings.has(held) && !!source.media;
  useEffect(() => {
    if (!held || !reading) return;
    // A damaged file must not keep the ones after it from being read.
    const timer = window.setTimeout(
      () => note(held, { state: "failed" }),
      probeTimeoutMs,
    );
    return () => window.clearTimeout(timer);
  }, [held, reading, note]);

  return (
    <FileMenuScope
      className="reply-media"
      resetKey={slots.map((slot) => slot.key).join("\n")}
    >
      <div ref={root}>
        <ul className="reply-audio-list">
          {slots.map((slot) => {
            if (!("item" in slot))
              return (
                <li key={slot.key}>
                  <MediaStatusTile kind="audio" call={slot.call} />
                </li>
              );
            const id = ids[slot.item]!;
            const state = readings.get(id);
            return (
              <li key={slot.key}>
                {state?.state === "file" ? (
                  <DescribedFileCard
                    {...items[slot.item]!}
                    describe={describe}
                  />
                ) : (
                  <AudioRow
                    // Other content starts anew.
                    key={id}
                    item={items[slot.item]!}
                    describe={describe}
                    audio={held === id ? source.media : undefined}
                    length={state?.state === "played" ? state.length : null}
                    failed={state?.state === "failed"}
                    onPlay={() => choose(id)}
                    onPlayingChange={setPlaying}
                    onLength={(length) => note(id, { state: "played", length })}
                    onFailure={() => {
                      // Its container is one that plays, what is in it is
                      // not: here it is a file like any other.
                      note(id, { state: "file" });
                      setChosen((current) => (current === id ? null : current));
                    }}
                  />
                )}
              </li>
            );
          })}
        </ul>
      </div>
    </FileMenuScope>
  );
}

function AudioRow({
  item,
  describe,
  ...player
}: {
  item: ReplyAudioItem;
  describe?: FileDescriber;
  audio?: FilePreviewPlayback;
  length: number | null;
  failed: boolean;
  onPlay: () => void;
  onPlayingChange: (playing: boolean) => void;
  onLength: (seconds: number | null) => void;
  onFailure: () => void;
}) {
  const name = fileName(item.displayPath);
  const trigger = useFileMenuTrigger(
    menuFile(item.target, item.displayPath, { openable: item.openable }),
  );
  const version = useFileDescription(
    item.target.kind === "outputVersion" ? item.target : null,
    describe,
  )?.version;
  const root = useRef<HTMLDivElement>(null);
  return (
    <div
      ref={root}
      role="group"
      aria-label={name}
      className="reply-audio"
      {...trigger}
    >
      <AudioPlayer name={name} {...player} />
      {version && (
        <VersionNote
          version={version}
          onLatest={
            item.onLatest &&
            (() =>
              item.onLatest?.(
                root.current?.querySelector<HTMLButtonElement>("button") ??
                  null,
              ))
          }
        />
      )}
    </div>
  );
}
