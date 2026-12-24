import { useEffect, useRef, useState, type CSSProperties } from "react";
import type { FilePreviewPlayback } from "../contracts/contracts.ts";
import { useI18n } from "../i18n/context.ts";
import { Icon } from "./ui/Icon.tsx";

/** 75 as 1:15, and 3675 as 1:01:15. */
export function playbackTime(seconds: number): string {
  const whole = Math.max(0, Math.floor(seconds));
  const pad = (value: number) => String(value).padStart(2, "0");
  const hours = Math.floor(whole / 3600);
  const minutes = Math.floor((whole % 3600) / 60);
  return hours
    ? `${hours}:${pad(minutes)}:${pad(whole % 60)}`
    : `${minutes}:${pad(whole % 60)}`;
}

/** How far an arrow key moves, in seconds. */
const step = 5;

/**
 * One audio file, played in place: its name, play and pause, where playing
 * stands and how long the file is. What it plays from may come only once
 * somebody asks (`onPlay`), and may go again: the place it had reached stays.
 */
export function AudioPlayer({
  name,
  audio,
  length: known = null,
  failed = false,
  onPlay,
  onPlayingChange,
  onLength,
  onFailure,
}: {
  name: string;
  audio?: FilePreviewPlayback;
  /** In seconds, when it was read before. */
  length?: number | null;
  failed?: boolean;
  /** Asked to play, whether or not there is something to play from yet. */
  onPlay?: () => void;
  onPlayingChange?: (playing: boolean) => void;
  /** Read from the file; null when the file does not say. */
  onLength?: (seconds: number | null) => void;
  onFailure: () => void;
}) {
  const { t } = useI18n();
  const element = useRef<HTMLAudioElement>(null);
  const [position, setPosition] = useState(0);
  const [playing, setPlaying] = useState(false);
  const [read, setRead] = useState<number | null>(null);
  const [asked, setAsked] = useState(false);
  const length = read ?? known;
  const src = audio?.src;
  const waiting = asked && !src && !failed;

  // Whatever else starts to play pauses this, and leaving pauses it too.
  useEffect(() => {
    const player = element.current!;
    const giveWay = (event: Event) => {
      if (event.target !== player) player.pause();
    };
    document.addEventListener("play", giveWay, true);
    return () => {
      document.removeEventListener("play", giveWay, true);
      player.pause();
    };
  }, []);
  useEffect(() => {
    if (!src) return;
    const player = element.current!;
    return () => {
      // An element keeps what it had loaded until it is told to load again.
      player.pause();
      player.load();
      setPlaying(false);
    };
  }, [src]);
  useEffect(() => {
    if (failed) setAsked(false);
  }, [failed]);
  useEffect(() => onPlayingChange?.(playing), [playing, onPlayingChange]);

  function start() {
    const player = element.current!;
    for (const video of document.querySelectorAll<HTMLVideoElement>(
      "video[controls]",
    ))
      if (!video.paused) video.pause();
    setAsked(false);
    // Paused it stays when the webview refuses: the next click plays it.
    void player.play().catch(() => {});
  }
  function toggle() {
    const player = element.current!;
    if (playing) return player.pause();
    onPlay?.();
    if (src) return start();
    // A webview that lets sound follow a click alone remembers the element
    // the click loaded, and lets it play once the file is here.
    player.load();
    setAsked(true);
  }
  function seek(seconds: number) {
    if (length === null) return;
    const next = Math.min(Math.max(0, seconds), length);
    setPosition(next);
    if (src) element.current!.currentTime = next;
  }

  const total = length === null ? "--:--" : playbackTime(length);
  const reached = playbackTime(position);
  return (
    <div className="audio-player">
      <button
        type="button"
        className="audio-player-toggle focus-ring"
        aria-label={t(playing ? "audio_player.pause" : "audio_player.play", {
          name,
        })}
        aria-busy={waiting || undefined}
        onClick={toggle}
      >
        <Icon name={waiting ? "loading" : playing ? "pause" : "play"} />
      </button>
      <div className="audio-player-body">
        <span className="audio-player-name" title={name}>
          {name}
        </span>
        {failed ? (
          <p role="status">{t("audio_player.failed")}</p>
        ) : (
          <div className="audio-player-track">
            <input
              type="range"
              className="audio-player-position focus-ring"
              aria-label={t("audio_player.position")}
              aria-valuetext={`${reached} / ${total}`}
              min={0}
              max={length ?? 0}
              step="any"
              value={position}
              disabled={length === null}
              style={
                {
                  "--audio-reached": `${length ? (position / length) * 100 : 0}%`,
                } as CSSProperties
              }
              onChange={(event) => seek(Number(event.currentTarget.value))}
              onKeyDown={(event) => {
                const back = ["ArrowLeft", "ArrowDown"].includes(event.key);
                if (!back && !["ArrowRight", "ArrowUp"].includes(event.key))
                  return;
                event.preventDefault();
                seek(position + (back ? -step : step));
              }}
            />
            <span className="audio-player-time" aria-hidden="true">
              {reached} / {total}
            </span>
          </div>
        )}
      </div>
      <audio
        ref={element}
        src={src}
        preload="metadata"
        onLoadedMetadata={(event) => {
          const player = event.currentTarget;
          const seconds = Number.isFinite(player.duration)
            ? player.duration
            : null;
          setRead(seconds);
          onLength?.(seconds);
          if (position > 0) player.currentTime = position;
          if (asked) start();
        }}
        onTimeUpdate={(event) => {
          if (src) setPosition(event.currentTarget.currentTime);
        }}
        onPlay={() => setPlaying(true)}
        onPause={() => setPlaying(false)}
        onEnded={() => setPosition(0)}
        onError={() => {
          if (src) onFailure();
        }}
      />
    </div>
  );
}
