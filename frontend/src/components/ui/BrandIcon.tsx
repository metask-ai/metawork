import deepseekUrl from "@lobehub/icons-static-svg/icons/deepseek.svg?url";
import doubaoUrl from "@lobehub/icons-static-svg/icons/doubao.svg?url";
import kimiUrl from "@lobehub/icons-static-svg/icons/kimi.svg?url";
import minimaxUrl from "@lobehub/icons-static-svg/icons/minimax.svg?url";
import glmUrl from "@lobehub/icons-static-svg/icons/zai.svg?url";
import hunyuanUrl from "@lobehub/icons-static-svg/icons/hunyuan.svg?url";
import qwenUrl from "@lobehub/icons-static-svg/icons/qwen.svg?url";
import claudeUrl from "@lobehub/icons-static-svg/icons/claude.svg?url";
import openaiUrl from "@lobehub/icons-static-svg/icons/openai.svg?url";
import geminiUrl from "@lobehub/icons-static-svg/icons/gemini.svg?url";
import mimoUrl from "@lobehub/icons-static-svg/icons/xiaomimimo.svg?url";
import metaskUrl from "../../../../assets/brand/logo-mark.svg?url";
import { Icon } from "./Icon.tsx";

const marks = {
  deepseek: deepseekUrl,
  doubao: doubaoUrl,
  kimi: kimiUrl,
  minimax: minimaxUrl,
  glm: glmUrl,
  hunyuan: hunyuanUrl,
  qwen: qwenUrl,
  claude: claudeUrl,
  openai: openaiUrl,
  gemini: geminiUrl,
  mimo: mimoUrl,
  metask: metaskUrl,
};

export type Brand = keyof typeof marks | "custom";

export function BrandIcon({ brand = "custom" }: { brand?: Brand }) {
  return (
    <span
      className="model-vendor-icon"
      data-vendor={brand}
      aria-hidden="true"
      style={
        brand === "custom" ? undefined : { maskImage: `url("${marks[brand]}")` }
      }
    >
      {brand === "custom" && <Icon name="box" />}
    </span>
  );
}
