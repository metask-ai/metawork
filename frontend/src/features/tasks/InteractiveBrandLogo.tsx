import { useEffect, useId, useRef } from "react";
import logoMarkUrl from "../../../../assets/brand/logo-ui-glass.png?url";
import { useI18n } from "../../i18n/context.ts";

/** The stationary button keeps pointer tracking stable as its body moves. */
export function InteractiveBrandLogo() {
  const { t } = useI18n();
  const root = useRef<HTMLButtonElement>(null);
  const graphic = useRef<SVGSVGElement>(null);
  const pokeBody = useRef<SVGGElement>(null);
  const map = useRef<SVGFEImageElement>(null);
  const displacement = useRef<SVGFEDisplacementMapElement>(null);
  const filterId = `logo-soft-${useId().replace(/:/g, "")}`;

  useEffect(() => {
    const element = root.current;
    const svg = graphic.current;
    const field = map.current;
    const deform = displacement.current;
    if (!element || !svg || !field || !deform) return;
    const motion = window.matchMedia("(prefers-reduced-motion: reduce)");
    const mouse = window.matchMedia("(hover: hover) and (pointer: fine)");
    const canvas = document.createElement("canvas");
    // Pad the map with neutral pixels to avoid displacing the outer filter bounds.
    canvas.width = canvas.height = 88;
    const context = canvas.getContext("2d");
    if (!context) return;
    let frame = 0;
    let previous = 0;
    let pointer: { x: number; y: number } | null = null;
    let x = 0,
      y = 0,
      vx = 0,
      vy = 0,
      dent = 0,
      vd = 0;
    let lastMap = "";
    let pokeAnimation: Animation | null = null;
    let pressed = false;
    let pressedPointer: number | null = null;
    let skipPointerClick = false;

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
      deform.setAttribute("scale", "0");
    };
    const drawField = (px: number, py: number) => {
      const key = `${Math.round(px)},${Math.round(py)}`;
      if (key === lastMap) return;
      lastMap = key;
      const pixels = context.createImageData(88, 88);
      for (let row = 0; row < 88; row++) {
        for (let col = 0; col < 88; col++) {
          const dx = col - 16 - px,
            dy = row - 16 - py;
          const falloff = Math.exp(-(dx * dx + dy * dy) / 180);
          const index = (row * 88 + col) * 4;
          // Sample outward at the contact: only this patch dents inward.
          pixels.data[index] = 128 + falloff * ((px - 28) * 3 + dx * 4);
          pixels.data[index + 1] = 128 + falloff * ((py - 28) * 3 + dy * 4);
          pixels.data[index + 2] = 128;
          pixels.data[index + 3] = 255;
        }
      }
      context.putImageData(pixels, 0, 0);
      field.setAttribute("href", canvas.toDataURL());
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
      const tx = Math.max(-10, Math.min(10, dx * 0.2 * pull));
      const ty = Math.max(-10, Math.min(10, dy * 0.2 * pull));
      const contact = near && Math.abs(dx - x) < 29 && Math.abs(dy - y) < 29;
      const targetDent = contact ? 10 : 0;
      if (contact) drawField(dx - x + 28, dy - y + 28);
      // Higher damping while following; released body makes two small swings.
      const damping = near ? 23 : 11;
      vx += ((tx - x) * 210 - vx * damping) * dt;
      vy += ((ty - y) * 210 - vy * damping) * dt;
      vd += ((targetDent - dent) * 240 - vd * (contact ? 22 : 12)) * dt;
      x += vx * dt;
      y += vy * dt;
      dent += vd * dt;
      svg.style.transform = `translate(${x.toFixed(3)}px, ${y.toFixed(3)}px) rotate(${(x * 0.5).toFixed(3)}deg)`;
      deform.setAttribute("scale", dent.toFixed(3));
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
        if (!near && !pressed) reset();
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
    const poke = (released = false) => {
      const body = pokeBody.current;
      if (!body || motion.matches) return;
      const from = released
        ? window.getComputedStyle(body).transform
        : "translateY(0) scale(1) rotate(0deg)";
      pokeAnimation?.cancel();
      const animation = body.animate(
        released
          ? [
              { transform: from, offset: 0 },
              {
                transform: "translateY(-7px) scale(0.94, 1.1) rotate(-5deg)",
                offset: 0.3,
              },
              {
                transform: "translateY(1px) scale(1.04, 0.97) rotate(3deg)",
                offset: 0.6,
              },
              {
                transform: "translateY(-1px) scale(0.99, 1.02) rotate(-1deg)",
                offset: 0.8,
              },
              { transform: "translateY(0) scale(1) rotate(0deg)", offset: 1 },
            ]
          : [
              { transform: "translateY(0) scale(1) rotate(0deg)", offset: 0 },
              {
                transform: "translateY(8px) scale(1.22, 0.65) rotate(0deg)",
                offset: 0.14,
              },
              {
                transform: "translateY(-7px) scale(0.94, 1.1) rotate(-5deg)",
                offset: 0.38,
              },
              {
                transform: "translateY(1px) scale(1.04, 0.97) rotate(3deg)",
                offset: 0.62,
              },
              {
                transform: "translateY(-1px) scale(0.99, 1.02) rotate(-1deg)",
                offset: 0.8,
              },
              { transform: "translateY(0) scale(1) rotate(0deg)", offset: 1 },
            ],
        {
          duration: released ? 620 : 720,
          easing: "cubic-bezier(0.22, 0.8, 0.35, 1)",
        },
      );
      pokeAnimation = animation;
      animation.onfinish = animation.oncancel = () => {
        if (pokeAnimation === animation) pokeAnimation = null;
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
        [
          { transform: from },
          { transform: "translateY(8px) scale(1.22, 0.65) rotate(0deg)" },
        ],
        { duration: 110, easing: "ease-out", fill: "forwards" },
      );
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
  }, []);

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
            <feImage
              ref={map}
              x="-16"
              y="-16"
              width="88"
              height="88"
              preserveAspectRatio="none"
              result="contact"
            />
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
          <image
            href={logoMarkUrl}
            width="56"
            height="56"
            filter={`url(#${filterId})`}
          />
        </g>
      </svg>
    </button>
  );
}
