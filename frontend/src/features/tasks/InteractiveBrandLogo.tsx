import { useEffect, useId, useRef } from "react";
import logoMarkUrl from "../../../../assets/brand/logo-mark.svg?url";
import { useI18n } from "../../i18n/context.ts";

// WebKit paints nothing for an element whose filter has an feImage that is
// still loading, and it reloads the image whenever href changes. So the dent
// is one fixed map, set once at mount and moved to the contact point, and the
// filter is attached only while a dent shows, after the map has decoded.
// Until mount the feImage holds a neutral pixel (1x1 rgba(128,128,128,255)),
// so the filter is never without a source.
const NEUTRAL_MAP =
  "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNoaGj4DwAFhAKAU5N0NgAAAABJRU5ErkJggg==";
const DENT_SIZE = 80;
const DENT_HALF = DENT_SIZE / 2;
let dentMapUrl: string | null | undefined;

/** R/G: the pull around the contact (128 = none); B: the contact falloff. */
function dentMap() {
  if (dentMapUrl !== undefined) return dentMapUrl;
  dentMapUrl = null;
  const canvas = document.createElement("canvas");
  canvas.width = canvas.height = DENT_SIZE;
  const context = canvas.getContext("2d");
  if (!context) return dentMapUrl;
  const pixels = context.createImageData(DENT_SIZE, DENT_SIZE);
  for (let row = 0; row < DENT_SIZE; row++) {
    for (let col = 0; col < DENT_SIZE; col++) {
      const dx = col - DENT_HALF,
        dy = row - DENT_HALF;
      const falloff = Math.exp(-(dx * dx + dy * dy) / 180);
      const index = (row * DENT_SIZE + col) * 4;
      // Sample outward at the contact: only this patch dents inward.
      pixels.data[index] = 128 + falloff * dx * 4;
      pixels.data[index + 1] = 128 + falloff * dy * 4;
      pixels.data[index + 2] = 255 * falloff;
      pixels.data[index + 3] = 255;
    }
  }
  context.putImageData(pixels, 0, 0);
  dentMapUrl = canvas.toDataURL();
  return dentMapUrl;
}

// R/G += falloff (B) times the contact's offset from the middle: the dented
// patch also shifts toward the middle, more the nearer it is to the rim.
function pushMatrix(px: number, py: number) {
  const kx = (((px - 28) * 3) / 255).toFixed(4);
  const ky = (((py - 28) * 3) / 255).toFixed(4);
  return `1 0 ${kx} 0 0 0 1 ${ky} 0 0 0 0 1 0 0 0 0 0 1 0`;
}

/** The stationary button keeps pointer tracking stable as its body moves. */
export function InteractiveBrandLogo() {
  const { t } = useI18n();
  const root = useRef<HTMLButtonElement>(null);
  const graphic = useRef<SVGSVGElement>(null);
  const pokeBody = useRef<SVGGElement>(null);
  const mark = useRef<SVGImageElement>(null);
  const map = useRef<SVGFEImageElement>(null);
  const push = useRef<SVGFEColorMatrixElement>(null);
  const displacement = useRef<SVGFEDisplacementMapElement>(null);
  const filterId = `logo-soft-${useId().replace(/:/g, "")}`;

  useEffect(() => {
    const element = root.current;
    const svg = graphic.current;
    const image = mark.current;
    const field = map.current;
    const tilt = push.current;
    const deform = displacement.current;
    if (!element || !svg || !image || !field || !tilt || !deform) return;
    const motion = window.matchMedia("(prefers-reduced-motion: reduce)");
    const mouse = window.matchMedia("(hover: hover) and (pointer: fine)");
    // The dent, and with it the filter, waits until the map has decoded.
    let mounted = true;
    let mapReady = false;
    const source = dentMap();
    if (source) {
      field.setAttribute("href", source);
      const decoded = new Image();
      decoded.src = source;
      decoded.decode().then(
        () => {
          mapReady = mounted;
        },
        () => {},
      );
    }
    let frame = 0;
    let previous = 0;
    let pointer: { x: number; y: number } | null = null;
    let x = 0,
      y = 0,
      vx = 0,
      vy = 0,
      dent = 0,
      vd = 0;
    let dented = false;
    let pokeAnimation: Animation | null = null;
    let pressed = false;
    let pressedPointer: number | null = null;
    let skipPointerClick = false;

    const hideDent = () => {
      dented = false;
      image.removeAttribute("filter");
      deform.setAttribute("scale", "0");
    };
    const reset = () => {
      pokeAnimation?.cancel();
      pokeAnimation = null;
      pressed = false;
      pressedPointer = null;
      skipPointerClick = false;
      cancelAnimationFrame(frame);
      frame = previous = 0;
      pointer = null;
      x = y = vx = vy = dent = vd = 0;
      svg.style.transform = "";
      hideDent();
    };
    const moveDent = (px: number, py: number) => {
      field.setAttribute("x", (px - DENT_HALF).toFixed(3));
      field.setAttribute("y", (py - DENT_HALF).toFixed(3));
      tilt.setAttribute("values", pushMatrix(px, py));
    };
    const tick = (now: number) => {
      const dt = previous ? Math.min((now - previous) / 1000, 1 / 30) : 1 / 60;
      previous = now;
      const box = element.getBoundingClientRect();
      const dx = pointer ? pointer.x - box.left - box.width / 2 : 0;
      const dy = pointer ? pointer.y - box.top - box.height / 2 : 0;
      const distance = pointer ? Math.hypot(dx, dy) : Infinity;
      const near = distance < 100;
      const pull = near ? Math.min(1, (100 - distance) / 45) : 0;
      const tx =
        pressed || pokeAnimation
          ? 0
          : Math.max(-10, Math.min(10, dx * 0.2 * pull));
      const ty =
        pressed || pokeAnimation
          ? 0
          : Math.max(-10, Math.min(10, dy * 0.2 * pull));
      const contact =
        mapReady && near && Math.abs(dx - x) < 29 && Math.abs(dy - y) < 29;
      const targetDent = contact && !pressed && !pokeAnimation ? 10 : 0;
      if (contact) moveDent(dx - x + 28, dy - y + 28);
      // Higher damping while following; released body makes two small swings.
      const damping = near ? 23 : 11;
      vx += ((tx - x) * 210 - vx * damping) * dt;
      vy += ((ty - y) * 210 - vy * damping) * dt;
      vd += ((targetDent - dent) * 240 - vd * (contact ? 22 : 12)) * dt;
      x += vx * dt;
      y += vy * dt;
      dent += vd * dt;
      svg.style.transform = `translate(${x.toFixed(3)}px, ${y.toFixed(3)}px) rotate(${(x * 0.5).toFixed(3)}deg)`;
      // The filter is on only while a dent shows.
      if (targetDent || Math.abs(dent) + Math.abs(vd) > 0.03) {
        if (!dented) {
          dented = true;
          image.setAttribute("filter", `url(#${filterId})`);
        }
        deform.setAttribute("scale", dent.toFixed(3));
      } else {
        dent = vd = 0;
        if (dented) hideDent();
      }
      if (
        Math.abs(tx - x) +
          Math.abs(ty - y) +
          Math.abs(vx) +
          Math.abs(vy) +
          Math.abs(targetDent - dent) +
          Math.abs(vd) >
        0.03
      ) {
        frame = requestAnimationFrame(tick);
      } else {
        if (!near && !pressed && !pokeAnimation) reset();
        else frame = previous = 0;
      }
    };
    const start = () => {
      if (!frame && !motion.matches && mouse.matches)
        frame = requestAnimationFrame(tick);
    };
    const move = (event: PointerEvent) => {
      if (event.pointerType !== "mouse" || motion.matches || !mouse.matches)
        return;
      pointer = { x: event.clientX, y: event.clientY };
      const box = element.getBoundingClientRect();
      if (
        Math.hypot(
          event.clientX - box.left - 28,
          event.clientY - box.top - 28,
        ) < 100 ||
        Math.abs(x) + Math.abs(y) + Math.abs(dent) > 0.03
      )
        start();
    };
    const leave = () => {
      pointer = null;
      start();
    };
    const restTransform = "translateY(0) scale(1) rotate(0deg)";
    const pressedTransform = "translateY(13px) scale(1.25, 0.52) rotate(0deg)";
    const springFrames = (from: string): Keyframe[] => [
      {
        transform: from,
        offset: 0,
        easing: "cubic-bezier(0.12, 0.7, 0.25, 1)",
      },
      {
        transform: "translateY(-24px) scale(0.93, 1.1) rotate(0deg)",
        offset: 0.28,
        easing: "cubic-bezier(0.45, 0, 0.75, 0.45)",
      },
      {
        transform: "translateY(4px) scale(1.1, 0.86) rotate(0deg)",
        offset: 0.56,
        easing: "cubic-bezier(0.16, 0.7, 0.3, 1)",
      },
      {
        transform: "translateY(-6px) scale(0.98, 1.04) rotate(0deg)",
        offset: 0.75,
        easing: "cubic-bezier(0.45, 0, 0.75, 0.45)",
      },
      {
        transform: "translateY(1px) scale(1.02, 0.97) rotate(0deg)",
        offset: 0.9,
        easing: "ease-out",
      },
      { transform: restTransform, offset: 1 },
    ];
    const poke = (released = false) => {
      const body = pokeBody.current;
      if (!body || motion.matches) return;
      const from = window.getComputedStyle(body).transform;
      pokeAnimation?.cancel();
      const animation = body.animate(
        released
          ? springFrames(from)
          : [
              { transform: from, offset: 0, easing: "ease-out" },
              ...springFrames(pressedTransform).map((keyframe) => ({
                ...keyframe,
                offset: 0.14 + Number(keyframe.offset) * 0.86,
              })),
            ],
        { duration: released ? 720 : 840, easing: "linear" },
      );
      pokeAnimation = animation;
      animation.onfinish = animation.oncancel = () => {
        if (pokeAnimation === animation) {
          pokeAnimation = null;
          start();
        }
      };
    };
    const press = (event: PointerEvent) => {
      const body = pokeBody.current;
      if (
        !body ||
        event.button !== 0 ||
        event.isPrimary === false ||
        motion.matches
      )
        return;
      const from = window.getComputedStyle(body).transform;
      pokeAnimation?.cancel();
      pressed = true;
      pressedPointer = event.pointerId;
      skipPointerClick = false;
      pokeAnimation = body.animate(
        [{ transform: from }, { transform: pressedTransform }],
        { duration: 110, easing: "ease-out", fill: "forwards" },
      );
      start();
    };
    const release = (event: PointerEvent) => {
      if (!pressed || event.pointerId !== pressedPointer) return;
      pressed = false;
      pressedPointer = null;
      skipPointerClick = true;
      poke(true);
    };
    const cancelPress = (event: PointerEvent) => {
      if (pressed && event.pointerId === pressedPointer) reset();
    };
    const click = (event: MouseEvent) => {
      if (skipPointerClick && event.detail > 0) {
        skipPointerClick = false;
        return;
      }
      skipPointerClick = false;
      poke();
    };
    element.addEventListener("pointerdown", press);
    window.addEventListener("pointerup", release);
    window.addEventListener("pointercancel", cancelPress);
    element.addEventListener("click", click);
    window.addEventListener("pointermove", move, { passive: true });
    document.documentElement.addEventListener("pointerleave", leave);
    window.addEventListener("blur", reset);
    motion.addEventListener("change", reset);
    mouse.addEventListener("change", reset);
    return () => {
      mounted = false;
      reset();
      element.removeEventListener("pointerdown", press);
      window.removeEventListener("pointerup", release);
      window.removeEventListener("pointercancel", cancelPress);
      element.removeEventListener("click", click);
      window.removeEventListener("pointermove", move);
      document.documentElement.removeEventListener("pointerleave", leave);
      window.removeEventListener("blur", reset);
      motion.removeEventListener("change", reset);
      mouse.removeEventListener("change", reset);
    };
  }, [filterId]);

  return (
    <button
      type="button"
      className="new-task-logo-interaction"
      ref={root}
      aria-label={t("task.poke_logo")}
    >
      <svg
        className="new-task-logo"
        ref={graphic}
        viewBox="0 0 56 56"
        aria-hidden="true"
      >
        <defs>
          <filter
            id={filterId}
            x="-30%"
            y="-30%"
            width="160%"
            height="160%"
            colorInterpolationFilters="sRGB"
          >
            {/* Neutral wherever the moving map does not reach. */}
            <feFlood floodColor="rgb(128, 128, 128)" result="flat" />
            <feImage
              ref={map}
              href={NEUTRAL_MAP}
              x={28 - DENT_HALF}
              y={28 - DENT_HALF}
              width={DENT_SIZE}
              height={DENT_SIZE}
              preserveAspectRatio="none"
              result="dentMap"
            />
            <feColorMatrix
              ref={push}
              in="dentMap"
              type="matrix"
              values={pushMatrix(28, 28)}
              result="dent"
            />
            <feMerge result="contact">
              <feMergeNode in="flat" />
              <feMergeNode in="dent" />
            </feMerge>
            <feDisplacementMap
              ref={displacement}
              in="SourceGraphic"
              in2="contact"
              scale="0"
              xChannelSelector="R"
              yChannelSelector="G"
            />
          </filter>
        </defs>
        <g ref={pokeBody} className="new-task-logo-poke">
          <image ref={mark} href={logoMarkUrl} width="56" height="56" />
        </g>
      </svg>
    </button>
  );
}
