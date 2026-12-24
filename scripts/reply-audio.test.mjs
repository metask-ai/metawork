import assert from "node:assert/strict";
import { join } from "node:path";
import test from "node:test";
import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
if (!dom.window.PointerEvent) dom.window.PointerEvent = dom.window.MouseEvent;
Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  Node: dom.window.Node,
  NodeFilter: dom.window.NodeFilter,
  DocumentFragment: dom.window.DocumentFragment,
  Element: dom.window.Element,
  HTMLElement: dom.window.HTMLElement,
  HTMLButtonElement: dom.window.HTMLButtonElement,
  MutationObserver: dom.window.MutationObserver,
  CustomEvent: dom.window.CustomEvent,
  PointerEvent: dom.window.PointerEvent,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  CSS: { escape: (value) => value },
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});

// A media element that plays what its source is said to hold: the lengths by
// source, in seconds. jsdom has the element and none of its behavior.
const lengths = new Map();
const media = dom.window.HTMLMediaElement.prototype;
const states = new WeakMap();
const stateOf = (element) => {
  if (!states.has(element))
    states.set(element, { paused: true, currentTime: 0, loads: 0 });
  return states.get(element);
};
Object.defineProperty(media, "paused", {
  configurable: true,
  get() {
    return stateOf(this).paused;
  },
});
Object.defineProperty(media, "duration", {
  configurable: true,
  get() {
    return lengths.get(this.getAttribute("src")) ?? NaN;
  },
});
Object.defineProperty(media, "currentTime", {
  configurable: true,
  get() {
    return stateOf(this).currentTime;
  },
  set(value) {
    stateOf(this).currentTime = value;
  },
});
media.play = async function () {
  stateOf(this).paused = false;
  this.dispatchEvent(new window.Event("play"));
};
media.pause = function () {
  if (stateOf(this).paused) return;
  stateOf(this).paused = true;
  this.dispatchEvent(new window.Event("pause"));
};
media.load = function () {
  stateOf(this).loads++;
  stateOf(this).currentTime = 0;
};

const { act, cleanup, fireEvent, render, screen } =
  await import("./renderer-testing-library.mjs");
const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const load = (path) => vite.ssrLoadModule(path);
const { AudioPlayer, playbackTime } = await load(
  "/src/components/AudioPlayer.tsx",
);
const { ReplyAudioGroup } = await load("/src/features/tasks/ReplyAudio.tsx");
const { FilePreviewView } = await load(
  "/src/features/task-panel/FilePreviewView.tsx",
);
const { FileMenuProvider } = await load("/src/components/FileMenu.tsx");
const { I18nContext } = await load("/src/i18n/context.ts");
const { translate } = await load("/src/i18n/runtime.ts");
test.after(() => vite.close());

function localized(child, locale = "en-US") {
  return createElement(
    I18nContext.Provider,
    {
      value: {
        locale,
        preference: locale,
        setPreference: () => {},
        t: (key, values) => translate(locale, key, values),
      },
    },
    createElement(
      FileMenuProvider,
      {
        value: {
          connected: true,
          canReference: true,
          perform: async () => null,
        },
      },
      child,
    ),
  );
}

const target = (outputId, kind = "output") => ({
  kind,
  taskId: "3",
  runId: "7",
  outputId,
});
const item = (id, values = {}) => ({
  target: target(id),
  displayPath: `generated-audio/${id}.mp3`,
  openable: true,
  contentVersion: "1",
  ...values,
});

/** A Host that hands out sources by output, and says which are held. */
function host(answers = {}) {
  const held = new Map();
  const asked = [];
  let count = 0;
  return {
    held,
    asked,
    load: async (requested, { priority, signal } = {}) => {
      const id = requested.outputId;
      asked.push(`${id}:${priority}`);
      const answer = answers[id];
      const said = typeof answer === "function" ? answer(asked) : answer;
      if (said && said.state)
        return { content: "", truncated: false, redacted: false, ...said };
      if (signal?.aborted) throw new DOMException("gone", "AbortError");
      const src = `blob:${id}-${++count}`;
      lengths.set(src, typeof said === "number" ? said : 90);
      let valid = true;
      const listeners = new Set();
      const release = () => {
        if (!valid) return;
        valid = false;
        held.delete(src);
        for (const listener of listeners) listener();
      };
      held.set(src, release);
      return {
        state: "ready",
        content: "",
        truncated: false,
        redacted: false,
        audio: {
          src,
          bytes: null,
          valid: () => valid,
          subscribe: (listener) => {
            listeners.add(listener);
            return () => listeners.delete(listener);
          },
        },
        release,
      };
    },
  };
}

const settle = () => act(async () => {});
const players = (root) => [...root.querySelectorAll(".audio-player")];
const element = (player) => player.querySelector("audio");
const slider = (player) => player.querySelector("input");
const button = (player) => player.querySelector("button");
const time = (player) =>
  player.querySelector(".audio-player-time")?.textContent;
async function arrive(player) {
  await settle();
  await act(async () => fireEvent.loadedMetadata(element(player)));
}
async function click(target) {
  await act(async () => fireEvent.click(target));
}

test("a length reads as minutes and seconds, and as hours past one", () => {
  for (const [seconds, text] of [
    [0, "0:00"],
    [9.9, "0:09"],
    [75, "1:15"],
    [359.99, "5:59"],
    [3675, "1:01:15"],
  ])
    assert.equal(playbackTime(seconds), text);
});

test("one audio file shows its name and length, plays, moves by the slider and the arrow keys, and pauses", async () => {
  const from = host({ speech: 90 });
  const { container } = render(
    localized(
      createElement(ReplyAudioGroup, {
        items: [item("speech")],
        load: from.load,
      }),
    ),
  );
  const [player] = players(container);
  assert.equal(
    player.querySelector(".audio-player-name").textContent,
    "speech.mp3",
  );
  // Before it was read there is nothing to move along.
  assert.equal(time(player), "0:00 / --:--");
  assert.equal(slider(player).disabled, true);
  await arrive(player);
  assert.equal(time(player), "0:00 / 1:30");
  assert.equal(slider(player).disabled, false);
  assert.equal(slider(player).getAttribute("aria-valuetext"), "0:00 / 1:30");
  // One alone is kept, so a click plays at once.
  assert.deepEqual(from.asked, ["speech:prefetch"]);
  assert.equal(from.held.size, 1);
  assert.equal(button(player).getAttribute("aria-label"), "Play speech.mp3");
  await click(button(player));
  assert.equal(element(player).paused, false);
  assert.equal(button(player).getAttribute("aria-label"), "Pause speech.mp3");
  await act(async () => {
    element(player).currentTime = 12;
    fireEvent.timeUpdate(element(player));
  });
  assert.equal(time(player), "0:12 / 1:30");
  await act(async () =>
    fireEvent.change(slider(player), { target: { value: "60" } }),
  );
  assert.equal(element(player).currentTime, 60);
  await act(async () =>
    fireEvent.keyDown(slider(player), { key: "ArrowRight" }),
  );
  assert.equal(element(player).currentTime, 65);
  await act(async () =>
    fireEvent.keyDown(slider(player), { key: "ArrowLeft" }),
  );
  assert.equal(element(player).currentTime, 60);
  assert.equal(time(player), "1:00 / 1:30");
  await click(button(player));
  assert.equal(element(player).paused, true);
  // At its end it is back at the start.
  await click(button(player));
  await act(async () => fireEvent.ended(element(player)));
  assert.equal(time(player), "0:00 / 1:30");
  assert.deepEqual(from.asked, ["speech:prefetch"]);
  cleanup();
  assert.equal(from.held.size, 0);
});

test("several are read one at a time for their lengths, and only the one asked for is held and heard", async () => {
  const from = host({ a: 10, b: 20, c: 30 });
  const { container } = render(
    localized(
      createElement(ReplyAudioGroup, {
        items: ["a", "b", "c"].map((id) => item(id)),
        load: from.load,
      }),
    ),
  );
  const [a, b, c] = players(container);
  for (const [index, player] of [a, b, c].entries()) {
    await settle();
    assert.equal(from.asked.length, index + 1);
    assert.equal(from.held.size, 1);
    await arrive(player);
  }
  await settle();
  assert.deepEqual([a, b, c].map(time), [
    "0:00 / 0:10",
    "0:00 / 0:20",
    "0:00 / 0:30",
  ]);
  assert.equal(from.held.size, 0);

  // A place can be chosen before there is anything to play from.
  await act(async () =>
    fireEvent.change(slider(b), { target: { value: "15" } }),
  );
  await click(button(b));
  assert.equal(from.asked.at(-1), "b:interactive");
  // The click loaded the element: a webview that asks for one remembers it.
  assert.equal(stateOf(element(b)).loads > 0, true);
  await arrive(b);
  assert.equal(element(b).paused, false);
  assert.equal(element(b).currentTime, 15);

  await click(button(a));
  assert.equal(element(b).paused, true);
  await arrive(a);
  assert.equal(element(a).paused, false);
  assert.equal(from.held.size, 1);
  assert.equal(time(b), "0:15 / 0:20");
  cleanup();
});

test("another reply's audio and any other media give way to the one that starts", async () => {
  const from = host({ one: 10, two: 20 });
  const group = (id) =>
    createElement(ReplyAudioGroup, {
      key: id,
      identity: id,
      items: [item(id)],
      load: from.load,
    });
  const { container } = render(
    localized(
      createElement(
        "div",
        null,
        group("one"),
        group("two"),
        createElement("video", { controls: true }),
      ),
    ),
  );
  const [one, two] = players(container);
  await arrive(one);
  await arrive(two);
  const video = container.querySelector("video");
  await act(async () => void video.play());
  await click(button(one));
  assert.equal(video.paused, true);
  assert.equal(element(one).paused, false);
  // What the other held is let go: a window holds little at once.
  assert.equal(from.held.size, 1);
  await click(button(two));
  await arrive(two);
  assert.equal(element(one).paused, true);
  assert.equal(element(two).paused, false);
  assert.equal(from.held.size, 1);
  await act(async () => void video.play());
  assert.equal(element(two).paused, true);
  cleanup();
});

test("audio is read near the view, goes on playing out of it, and is let go once paused there", async () => {
  const observers = [];
  const original = globalThis.IntersectionObserver;
  globalThis.IntersectionObserver = class {
    constructor(callback) {
      this.show = (isIntersecting) => callback([{ isIntersecting }]);
      observers.push(this);
    }
    observe() {}
    disconnect() {}
  };
  try {
    const from = host({ speech: 90 });
    const { container } = render(
      localized(
        createElement(ReplyAudioGroup, {
          items: [item("speech")],
          load: from.load,
        }),
      ),
    );
    const [player] = players(container);
    const show = (visible) =>
      act(async () => {
        for (const observer of observers) observer.show(visible);
      });
    await settle();
    assert.deepEqual(from.asked, []);
    await show(true);
    await arrive(player);
    await click(button(player));
    await show(false);
    assert.equal(element(player).paused, false);
    assert.equal(from.held.size, 1);
    await click(button(player));
    await settle();
    assert.equal(from.held.size, 0);
    assert.equal(time(player), "0:00 / 1:30");
  } finally {
    cleanup();
    if (original === undefined) delete globalThis.IntersectionObserver;
    else globalThis.IntersectionObserver = original;
  }
});

test("one that cannot play says so, keeps its menu and is tried again on the next click", async () => {
  let broken = true;
  const from = host({ speech: () => (broken ? { state: "error" } : 30) });
  const { container } = render(
    localized(
      createElement(ReplyAudioGroup, {
        items: [item("speech")],
        load: from.load,
      }),
      "zh-CN",
    ),
  );
  await settle();
  const [player] = players(container);
  assert.equal(
    player.querySelector("[role=status]").textContent,
    "无法播放音频",
  );
  await act(async () =>
    fireEvent.keyDown(button(player), { key: "F10", shiftKey: true }),
  );
  assert.equal(
    (await screen.findByRole("menu")).textContent.includes("另存为"),
    true,
  );
  broken = false;
  await click(button(player));
  await arrive(player);
  assert.equal(element(player).paused, false);
  assert.equal(player.querySelector("[role=status]") === null, true);
  // It holds what this window cannot decode: a file like any other.
  await act(async () => fireEvent.error(element(player)));
  await settle();
  assert.equal(players(container).length, 0);
  assert.equal(
    container.querySelector(".file-card-name").textContent,
    "speech.mp3",
  );
  assert.equal(from.held.size, 0);
  cleanup();
});

test("a full window leaves the length open, and playing waits for the room others give up", async () => {
  let full = 2;
  const from = host({
    speech: () => (full-- > 0 ? { state: "error", reason: "capacity" } : 30),
  });
  const { container } = render(
    localized(
      createElement(ReplyAudioGroup, {
        items: [item("speech")],
        load: from.load,
      }),
    ),
  );
  await settle();
  const [player] = players(container);
  // Read ahead of time there was no room: that is no failure.
  assert.equal(time(player), "0:00 / --:--");
  await click(button(player));
  assert.equal(button(player).getAttribute("aria-busy"), "true");
  await act(async () => new Promise((resolve) => setTimeout(resolve, 260)));
  await arrive(player);
  assert.deepEqual(from.asked, [
    "speech:prefetch",
    "speech:interactive",
    "speech:interactive",
  ]);
  assert.equal(element(player).paused, false);
  assert.equal(time(player), "0:00 / 0:30");
  cleanup();
});

test("a file that is no longer audio is a card, and an earlier version says which it is", async () => {
  const from = host({ changed: { state: "unsupported" }, kept: 20 });
  let latest = 0;
  const { container } = render(
    localized(
      createElement(ReplyAudioGroup, {
        items: [
          item("changed"),
          item("kept", {
            target: target("kept", "outputVersion"),
            onLatest: () => latest++,
          }),
        ],
        load: from.load,
        describe: async (asked) =>
          asked.kind === "outputVersion"
            ? {
                state: "ready",
                file: { kind: "audio", sizeBytes: "20" },
                version: { number: 2, unavailable: null },
              }
            : {
                state: "ready",
                file: { kind: "file", sizeBytes: "2048", previewable: false },
              },
      }),
    ),
  );
  await settle();
  await settle();
  assert.equal(
    container.querySelector(".file-card-name").textContent,
    "changed.mp3",
  );
  const [player] = players(container);
  await arrive(player);
  const note = container.querySelector(".file-version-note");
  assert.equal(note.textContent.includes("2"), true);
  await click(note.querySelector("button"));
  assert.equal(latest, 1);
  cleanup();
});

test("a turn's calls hold rows until their files take them, and say why they failed", () => {
  const call = (order, state, reason = null) => ({
    order,
    state,
    paths: [],
    reason,
  });
  const { container } = render(
    localized(
      createElement(ReplyAudioGroup, {
        items: [item("done")],
        slots: [
          { key: "call:1", item: 0 },
          { key: "call:2", call: call("2", "generating") },
          { key: "call:3", call: call("3", "stopped") },
          { key: "call:4", call: call("4", "failed", "insufficient_balance") },
          {
            key: "call:5",
            call: call("5", "failed", "previous_outcome_unknown"),
          },
        ],
        load: host().load,
      }),
      "zh-CN",
    ),
  );
  assert.deepEqual(
    [...container.querySelectorAll("li")].map((row) =>
      row.querySelector(".audio-player")
        ? "player"
        : [...row.querySelectorAll("strong, span:not([aria-hidden])")]
            .map((part) => part.textContent)
            .join("/"),
    ),
    [
      "player",
      "正在生成音频",
      "已停止",
      "生成失败/余额不足",
      "生成失败/上一段音频结果未知，未重复提交",
    ],
  );
  cleanup();
});

test("the right-side preview plays audio with the same player, and says when it cannot", async () => {
  const from = host({ speech: 90 });
  const preview = await from.load(target("speech"));
  const props = {
    state: {
      selected: {
        id: "1",
        title: "speech.mp3",
        displayPath: "results/speech.mp3",
      },
      phase: "settled",
      preview,
    },
    mode: "preview",
    scrollTop: 0,
    onModeChange: () => {},
    onScrollTopChange: () => {},
    onRetry: () => {},
    webLink: () => null,
  };
  const { container } = render(
    localized(createElement(FilePreviewView, props)),
  );
  const [player] = players(container);
  await arrive(player);
  assert.equal(
    player.querySelector(".audio-player-name").textContent,
    "speech.mp3",
  );
  await click(button(player));
  assert.equal(element(player).paused, false);
  assert.equal(time(player), "0:00 / 1:30");
  // The Host took it back: a new authorization, or another file.
  await act(async () => preview.release());
  assert.equal(element(player).paused, true);
  assert.equal(
    player.querySelector("[role=status]").textContent,
    "Could not play the audio",
  );
  cleanup();
  assert.equal(typeof AudioPlayer, "function");
});
