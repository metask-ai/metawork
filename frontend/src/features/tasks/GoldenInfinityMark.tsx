import { useEffect, useRef } from "react";

const PHI = (1 + Math.sqrt(5)) / 2;
const INV_PHI = 1 / PHI;
const GOLDEN_ANGLE = Math.PI * 2 * (1 - INV_PHI);

const CANVAS_W = 540;
const CANVAS_H = 290;
const RX = 136;
const RY = RX / PHI;
const CX_PARAM = 0.28;
const CY_PARAM = 0.16;
const SIN2_PEAK = (1 - Math.sqrt(1 - CY_PARAM)) / CY_PARAM;
const G_MAX =
  Math.sqrt(SIN2_PEAK * (1 - SIN2_PEAK)) / (1 - CY_PARAM * SIN2_PEAK);

const DA = 13.4;
const DB = 8.28;
const BASE_A = RX - DA - 1.2;
const BASE_RY = RY - DB - 4.0;
const BASE_B = BASE_RY / G_MAX;
const TOTAL_STRANDS = 21;
const LUT_STEPS = 512;
const TICK_COUNT = 89;
const CURVE_SEGS = 240;

type StrandDef = {
  k: number;
  voice: 1 | 2 | 3;
  basePhi: number;
};

type LutPoint = {
  t: number;
  s: number;
  x: number;
  y: number;
  nx: number;
  ny: number;
};

const STRAND_DEFS: readonly StrandDef[] = Array.from(
  { length: TOTAL_STRANDS },
  (_, k) => {
    const voice: 1 | 2 | 3 =
      k === 0 || k === 7 || k === 14
        ? 1
        : k === 2 || k === 5 || k === 9 || k === 13 || k === 17
          ? 2
          : 3;
    const u = k / TOTAL_STRANDS;
    return {
      k,
      voice,
      basePhi: u * Math.PI * 2 + 0.14 * Math.sin(u * Math.PI * 4),
    };
  },
);

function lemniscatePoint(
  cx: number,
  cy: number,
  t: number,
  a: number,
  b: number,
  theta: number,
) {
  const s = Math.sin(t);
  const c = Math.cos(t);
  const lx = (a * s) / (1.0 + CX_PARAM * c * c);
  const ly = (b * s * c) / (1.0 - CY_PARAM * s * s);
  const ct = Math.cos(theta);
  const st = Math.sin(theta);
  return {
    x: cx + lx * ct - ly * st,
    y: cy + lx * st + ly * ct,
  };
}

function buildBaseLut(cx: number, cy: number) {
  const lut: LutPoint[] = [];
  let acc = 0;
  let prev = lemniscatePoint(cx, cy, 0, BASE_A, BASE_B, 0);
  for (let i = 0; i <= LUT_STEPS; i++) {
    const t = (i / LUT_STEPS) * Math.PI * 2;
    const pt = lemniscatePoint(cx, cy, t, BASE_A, BASE_B, 0);
    const p1 = lemniscatePoint(cx, cy, t - 0.001, BASE_A, BASE_B, 0);
    const p2 = lemniscatePoint(cx, cy, t + 0.001, BASE_A, BASE_B, 0);
    const dx = p2.x - p1.x;
    const dy = p2.y - p1.y;
    const len = Math.hypot(dx, dy) || 1;
    if (i > 0) acc += Math.hypot(pt.x - prev.x, pt.y - prev.y);
    lut.push({ t, s: acc, x: pt.x, y: pt.y, nx: -dy / len, ny: dx / len });
    prev = pt;
  }
  return { lut, totalLen: acc };
}

function sampleLut(lut: readonly LutPoint[], totalLen: number, u: number) {
  const target = (((u % 1) + 1) % 1) * totalLen;
  let lo = 0;
  let hi = LUT_STEPS;
  while (lo < hi) {
    const mid = (lo + hi) >> 1;
    if (lut[mid].s < target) lo = mid + 1;
    else hi = mid;
  }
  const i = Math.max(1, lo);
  const a = lut[i - 1];
  const b = lut[i];
  const r = (target - a.s) / Math.max(1e-6, b.s - a.s);
  return {
    t: a.t + (b.t - a.t) * r,
    x: a.x + (b.x - a.x) * r,
    y: a.y + (b.y - a.y) * r,
    nx: a.nx + (b.nx - a.nx) * r,
    ny: a.ny + (b.ny - a.ny) * r,
  };
}

function readPalette(element: HTMLElement) {
  const isDark =
    document.documentElement.dataset.theme === "dark" ||
    document.documentElement.classList.contains("dark");
  const computed = getComputedStyle(element);
  const canvasBg =
    computed.getPropertyValue("--ui-surface-canvas").trim() ||
    (isDark ? "#0f1115" : "#f7f7f7");
  if (isDark) {
    return {
      bg: canvasBg,
      inkRgb: "238, 238, 244",
      accentRgb: "162, 128, 214",
      accentHex: "#a280d6",
      counterRgb: "196, 198, 210",
      counterHex: "#c4c6d2",
      midNodeHex: "#9a9da8",
      softNodeHex: "#7b7f8c",
    };
  }
  return {
    bg: canvasBg,
    inkRgb: "23, 23, 27",
    accentRgb: "104, 64, 150",
    accentHex: "#684096",
    counterRgb: "56, 56, 64",
    counterHex: "#45454d",
    midNodeHex: "#52525b",
    softNodeHex: "#787882",
  };
}

export function GoldenInfinityMark() {
  const hostRef = useRef<HTMLDivElement>(null);
  const canvasRef = useRef<HTMLCanvasElement>(null);

  useEffect(() => {
    const canvas = canvasRef.current;
    const host = hostRef.current;
    if (!canvas || !host) return;
    if (
      typeof navigator !== "undefined" &&
      /\bjsdom\b/i.test(navigator.userAgent)
    ) {
      return;
    }
    let ctx: CanvasRenderingContext2D | null = null;
    try {
      ctx = canvas.getContext("2d");
    } catch {
      return;
    }
    if (!ctx) return;
    const context = ctx;

    const dpr = Math.min(window.devicePixelRatio || 1, 2);
    canvas.width = CANVAS_W * dpr;
    canvas.height = CANVAS_H * dpr;
    context.setTransform(dpr, 0, 0, dpr, 0, 0);

    const cx = CANVAS_W * 0.5;
    const cy = CANVAS_H * 0.5;
    const { lut, totalLen } = buildBaseLut(cx, cy);

    let targetHover = 0;
    let curHover = 0;
    const onEnter = () => {
      targetHover = 1;
    };
    const onLeave = () => {
      targetHover = 0;
    };
    host.addEventListener("pointerenter", onEnter);
    host.addEventListener("pointerleave", onLeave);

    let palette = readPalette(host);
    const themeObserver = new MutationObserver(() => {
      palette = readPalette(host);
    });
    themeObserver.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ["data-theme", "class"],
    });

    function strandParams(def: StrandDef, time: number, breath: number) {
      const phi = def.basePhi - time * (0.54 * INV_PHI);
      const spread = 1 + breath * 0.1;
      const c = Math.cos(phi);
      const s = Math.sin(phi);
      const sc = Math.sign(c) * Math.pow(Math.abs(c), 0.84);
      const ss = Math.sign(s) * Math.pow(Math.abs(s), 0.84);
      return {
        a: BASE_A + DA * spread * sc,
        b: (BASE_RY + DB * spread * ss) / G_MAX,
        theta: 0.05 * spread * Math.sin(phi + GOLDEN_ANGLE * 0.25),
      };
    }

    function render(time: number) {
      context.clearRect(0, 0, CANVAS_W, CANVAS_H);
      const xf = RX * INV_PHI;
      const leftFocusX = cx - xf;
      const rightFocusX = cx + xf;
      const focalRingR = RY / (PHI * PHI);

      context.strokeStyle = `rgba(${palette.inkRgb}, 0.055)`;
      context.lineWidth = 0.75;
      context.beginPath();
      context.moveTo(cx - (RX + 28), cy);
      context.lineTo(cx - (RX + 14), cy);
      context.moveTo(cx + (RX + 14), cy);
      context.lineTo(cx + (RX + 28), cy);
      context.moveTo(cx, cy - (RY + 22));
      context.lineTo(cx, cy - (RY + 11));
      context.moveTo(cx, cy + (RY + 11));
      context.lineTo(cx, cy + (RY + 22));
      context.stroke();

      context.strokeStyle = `rgba(${palette.inkRgb}, 0.15)`;
      context.lineWidth = 0.8;
      for (const fx of [leftFocusX, rightFocusX]) {
        context.beginPath();
        context.moveTo(fx - 3.8, cy);
        context.lineTo(fx + 3.8, cy);
        context.moveTo(fx, cy - 3.8);
        context.lineTo(fx, cy + 3.8);
        context.stroke();
      }

      context.save();
      context.setLineDash([1.5, 4.5]);
      context.strokeStyle = `rgba(${palette.inkRgb}, 0.065)`;
      context.lineWidth = 0.7;
      context.beginPath();
      context.arc(leftFocusX, cy, focalRingR, 0, Math.PI * 2);
      context.stroke();
      context.beginPath();
      context.arc(rightFocusX, cy, focalRingR, 0, Math.PI * 2);
      context.stroke();
      context.restore();

      const pulseU1 = (((time * 0.085) % 1) + 1) % 1;
      const pulseU2 = (pulseU1 + INV_PHI) % 1;
      const waistExclusion = (RX / (PHI * PHI * PHI)) * 1.25;

      for (let i = 0; i < TICK_COUNT; i++) {
        const u = i / TICK_COUNT;
        const p = sampleLut(lut, totalLen, u);
        if (Math.abs(p.x - cx) < waistExclusion) continue;
        const envPt = lemniscatePoint(
          cx,
          cy,
          p.t,
          RX + 3.0,
          (RY + 2.6) / G_MAX,
          0,
        );
        const focusX = envPt.x >= cx ? rightFocusX : leftFocusX;
        const signOut =
          (envPt.x - focusX) * p.nx + (envPt.y - cy) * p.ny >= 0 ? 1 : -1;
        const ox = p.nx * signOut;
        const oy = p.ny * signOut;
        const d1 = Math.min(Math.abs(u - pulseU1), 1 - Math.abs(u - pulseU1));
        const d2 = Math.min(Math.abs(u - pulseU2), 1 - Math.abs(u - pulseU2));
        const w = Math.max(
          d1 < 0.125 ? Math.pow(1 - d1 / 0.125, 2) : 0,
          d2 < 0.125 ? Math.pow(1 - d2 / 0.125, 2) * INV_PHI : 0,
        );
        const isMajor = i % 8 === 0;
        const isMed = !isMajor && i % 4 === 0;
        const tickLen = (isMajor ? 5.8 : isMed ? 3.6 : 2.2) + w * 3.4;
        const x0 = envPt.x + ox * 5.0;
        const y0 = envPt.y + oy * 5.0;
        context.beginPath();
        context.moveTo(x0, y0);
        context.lineTo(x0 + ox * tickLen, y0 + oy * tickLen);
        if (w > 0.34) {
          context.strokeStyle = `rgba(${palette.accentRgb}, ${(0.2 + w * 0.56).toFixed(3)})`;
          context.lineWidth = isMajor ? 1.0 : 0.85;
        } else {
          context.strokeStyle = `rgba(${palette.inkRgb}, ${isMajor ? 0.17 : isMed ? 0.11 : 0.068})`;
          context.lineWidth = isMajor ? 0.85 : 0.62;
        }
        context.stroke();
      }

      const drawStrand = (def: StrandDef, style: string, lw: number) => {
        const sp = strandParams(def, time, curHover);
        context.beginPath();
        for (let i = 0; i <= CURVE_SEGS; i++) {
          const pt = lemniscatePoint(
            cx,
            cy,
            (i / CURVE_SEGS) * Math.PI * 2,
            sp.a,
            sp.b,
            sp.theta,
          );
          if (i === 0) context.moveTo(pt.x, pt.y);
          else context.lineTo(pt.x, pt.y);
        }
        context.closePath();
        context.strokeStyle = style;
        context.lineWidth = lw;
        context.stroke();
      };

      for (const def of STRAND_DEFS) {
        if (def.voice === 3) {
          drawStrand(def, `rgba(${palette.inkRgb}, 0.088)`, 0.54);
        }
      }
      for (const def of STRAND_DEFS) {
        if (def.voice !== 2) continue;
        const accentVoice = def.k === 5 || def.k === 13;
        drawStrand(
          def,
          accentVoice
            ? `rgba(${palette.accentRgb}, 0.30)`
            : `rgba(${palette.inkRgb}, 0.18)`,
          accentVoice ? 0.82 : 0.76,
        );
      }
      drawStrand(STRAND_DEFS[7], `rgba(${palette.inkRgb}, 0.30)`, 0.98);
      drawStrand(STRAND_DEFS[14], `rgba(${palette.inkRgb}, 0.24)`, 0.9);
      drawStrand(STRAND_DEFS[0], `rgba(${palette.accentRgb}, 0.72)`, 1.22);

      const drawKinetic = (
        def: StrandDef,
        headU: number,
        spanU: number,
        rgb: string,
        maxW: number,
      ) => {
        const sp = strandParams(def, time, curHover);
        const segs = 68;
        for (let i = 0; i < segs; i++) {
          const f0 = i / segs;
          const f1 = (i + 1) / segs;
          const p0 = lemniscatePoint(
            cx,
            cy,
            sampleLut(lut, totalLen, headU - (1 - f0) * spanU).t,
            sp.a,
            sp.b,
            sp.theta,
          );
          const p1 = lemniscatePoint(
            cx,
            cy,
            sampleLut(lut, totalLen, headU - (1 - f1) * spanU).t,
            sp.a,
            sp.b,
            sp.theta,
          );
          const env = Math.sin(f1 * Math.PI * 0.92);
          context.beginPath();
          context.moveTo(p0.x, p0.y);
          context.lineTo(p1.x, p1.y);
          context.strokeStyle = `rgba(${rgb}, ${(0.14 + Math.pow(f1, 1.3) * 0.86).toFixed(3)})`;
          context.lineWidth = 0.8 + env * maxW;
          context.lineCap = "round";
          context.stroke();
        }
      };

      drawKinetic(STRAND_DEFS[0], pulseU1, 0.24, palette.accentRgb, 1.45);
      drawKinetic(
        STRAND_DEFS[7],
        pulseU2,
        0.24 * INV_PHI,
        palette.counterRgb,
        0.98,
      );

      const nodes = [
        {
          def: STRAND_DEFS[0],
          u: pulseU1,
          r: 2.8,
          fill: palette.accentHex,
          accent: true,
          ring: true,
        },
        {
          def: STRAND_DEFS[7],
          u: pulseU2,
          r: 2.1,
          fill: palette.counterHex,
          accent: false,
          ring: true,
        },
        {
          def: STRAND_DEFS[5],
          u: (pulseU1 + INV_PHI * 0.5) % 1,
          r: 1.5,
          fill: palette.accentHex,
          accent: true,
          ring: false,
        },
        {
          def: STRAND_DEFS[14],
          u: (pulseU2 + INV_PHI * 0.5) % 1,
          r: 1.35,
          fill: palette.midNodeHex,
          accent: false,
          ring: false,
        },
        {
          def: STRAND_DEFS[13],
          u: (pulseU1 + INV_PHI * 1.25) % 1,
          r: 1.2,
          fill: palette.softNodeHex,
          accent: false,
          ring: false,
        },
      ];

      for (const nd of nodes) {
        const sp = strandParams(nd.def, time, curHover);
        const pt = lemniscatePoint(
          cx,
          cy,
          sampleLut(lut, totalLen, nd.u).t,
          sp.a,
          sp.b,
          sp.theta,
        );
        if (nd.ring) {
          context.beginPath();
          context.arc(pt.x, pt.y, nd.r * PHI + 1.6, 0, Math.PI * 2);
          context.strokeStyle = nd.accent
            ? `rgba(${palette.accentRgb}, 0.28)`
            : `rgba(${palette.inkRgb}, 0.20)`;
          context.lineWidth = 0.85;
          context.stroke();
        }
        context.beginPath();
        context.arc(pt.x, pt.y, nd.r, 0, Math.PI * 2);
        context.fillStyle = nd.fill;
        context.fill();
        if (nd.ring) {
          context.beginPath();
          context.arc(pt.x, pt.y, nd.r / (PHI * PHI), 0, Math.PI * 2);
          context.fillStyle = palette.bg;
          context.fill();
        }
      }
    }

    const reducedMotion =
      typeof window.matchMedia === "function" &&
      window.matchMedia("(prefers-reduced-motion: reduce)").matches;

    let rafId = 0;
    const t0 = performance.now();

    const tick = (now: number) => {
      curHover += (targetHover - curHover) * 0.08;
      const elapsed = reducedMotion ? 2.85 : 2.85 + (now - t0) * 0.001;
      render(elapsed);
      if (!reducedMotion) {
        rafId = window.requestAnimationFrame(tick);
      }
    };

    render(2.85);
    if (!reducedMotion) {
      rafId = window.requestAnimationFrame(tick);
    }

    return () => {
      window.cancelAnimationFrame(rafId);
      themeObserver.disconnect();
      host.removeEventListener("pointerenter", onEnter);
      host.removeEventListener("pointerleave", onLeave);
    };
  }, []);

  return (
    <div ref={hostRef} className="new-task-infinity" aria-hidden="true">
      <canvas ref={canvasRef} className="new-task-infinity-canvas" />
      <span className="new-task-wordmark">METAWORK</span>
    </div>
  );
}
