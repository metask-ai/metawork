// Editorial display hints adapted from the user-selected Metask UI branch.
// Never used to infer capabilities, actual billing, or a model selection.
const presentations = {
  "glm-5.3": {
    label: "model_picker.guide.glm_5_3.label",
    description: "model_picker.guide.glm_5_3.description",
    tone: "primary",
    rank: 0,
  },
  "glm-5.3-flash": {
    label: "model_picker.guide.glm_5_3_flash.label",
    description: "model_picker.guide.glm_5_3_flash.description",
    tone: "daily",
    rank: 1,
  },
  "deepseek-v4.1-flash-1017": {
    label: "model_picker.guide.deepseek_v4_1_flash_1017.label",
    description: "model_picker.guide.deepseek_v4_1_flash_1017.description",
    tone: "saving",
    rank: 2,
  },
  "claude-fable-5-1": {
    label: "model_picker.guide.claude_fable_5_1.label",
    description: "model_picker.guide.claude_fable_5_1.description",
    tone: "scenario",
    rank: 3,
  },
  "claude-opus-5-5": {
    label: "model_picker.guide.claude_opus_5_5.label",
    description: "model_picker.guide.claude_opus_5_5.description",
    tone: "claude",
    rank: 3,
  },
  "claude-sonnet-5": {
    label: "model_picker.guide.claude_sonnet_5.label",
    description: "model_picker.guide.claude_sonnet_5.description",
    tone: "scenario",
    rank: 3,
  },
  "doubao-seed-2-1-pro-260628": {
    label: "model_picker.guide.doubao_seed_2_1_pro_260628.label",
    description: "model_picker.guide.doubao_seed_2_1_pro_260628.description",
    tone: "scenario",
    rank: 3,
  },
  "doubao-seed-2-1-pro-260915": {
    label: "model_picker.guide.doubao_seed_2_1_pro_260915.label",
    description: "model_picker.guide.doubao_seed_2_1_pro_260915.description",
    tone: "scenario",
    rank: 3,
  },
  "gemini-3.8-flash": {
    label: "model_picker.guide.gemini_3_8_flash.label",
    description: "model_picker.guide.gemini_3_8_flash.description",
    tone: "scenario",
    rank: 3,
  },
  "gemini-4-argon": {
    label: "model_picker.guide.gemini_4_argon.label",
    description: "model_picker.guide.gemini_4_argon.description",
    tone: "scenario",
    rank: 3,
  },
  "gemini-4-carbon": {
    label: "model_picker.guide.gemini_4_carbon.label",
    description: "model_picker.guide.gemini_4_carbon.description",
    tone: "gemini",
    rank: 3,
  },
  "gemini-4-hydrogen": {
    label: "model_picker.guide.gemini_4_hydrogen.label",
    description: "model_picker.guide.gemini_4_hydrogen.description",
    tone: "scenario",
    rank: 3,
  },
  "gemini-4-neon": {
    label: "model_picker.guide.gemini_4_neon.label",
    description: "model_picker.guide.gemini_4_neon.description",
    tone: "scenario",
    rank: 3,
  },
  "gpt-6.1-sol": {
    label: "model_picker.guide.gpt_6_1_sol.label",
    description: "model_picker.guide.gpt_6_1_sol.description",
    tone: "scenario",
    rank: 3,
  },
  "gpt-6.2-astra": {
    label: "model_picker.guide.gpt_6_2_astra.label",
    description: "model_picker.guide.gpt_6_2_astra.description",
    tone: "scenario",
    rank: 3,
  },
  "gpt-6.2-sol": {
    label: "model_picker.guide.gpt_6_2_sol.label",
    description: "model_picker.guide.gpt_6_2_sol.description",
    tone: "scenario",
    rank: 3,
  },
  "hy4-flash": {
    label: "model_picker.guide.hy4_flash.label",
    description: "model_picker.guide.hy4_flash.description",
    tone: "scenario",
    rank: 3,
  },
  hy4: {
    label: "model_picker.guide.hy4.label",
    description: "model_picker.guide.hy4.description",
    tone: "scenario",
    rank: 3,
  },
  "mimo-v2.6-flash": {
    label: "model_picker.guide.mimo_v2_6_flash.label",
    description: "model_picker.guide.mimo_v2_6_flash.description",
    tone: "scenario",
    rank: 3,
  },
  "mimo-v2.6-pro": {
    label: "model_picker.guide.mimo_v2_6_pro.label",
    description: "model_picker.guide.mimo_v2_6_pro.description",
    tone: "scenario",
    rank: 3,
  },
  "qwen3.8-flash": {
    label: "model_picker.guide.qwen3_8_flash.label",
    description: "model_picker.guide.qwen3_8_flash.description",
    tone: "scenario",
    rank: 3,
  },
  "qwen3.8-max": {
    label: "model_picker.guide.qwen3_8_max.label",
    description: "model_picker.guide.qwen3_8_max.description",
    tone: "scenario",
    rank: 3,
  },
  "qwen3.8-omni-flash": {
    label: "model_picker.guide.qwen3_8_omni_flash.label",
    description: "model_picker.guide.qwen3_8_omni_flash.description",
    tone: "scenario",
    rank: 3,
  },
  "qwen4-max": {
    label: "model_picker.guide.qwen4_max.label",
    description: "model_picker.guide.qwen4_max.description",
    tone: "scenario",
    rank: 3,
  },
  "kimi-k3.1-pro": {
    label: "model_picker.guide.kimi_k3_1_pro.label",
    description: "model_picker.guide.kimi_k3_1_pro.description",
    tone: "scenario",
    rank: 3,
  },
} as const;
export function modelPresentation(model: {
  selectionId: string;
  displayName: string;
  group?: "custom";
}) {
  if (model.group === "custom") return null;
  let id = model.selectionId;
  if (id.startsWith("[")) {
    try {
      const ref: unknown = JSON.parse(id);
      if (
        !Array.isArray(ref) ||
        ref[0] !== "metask" ||
        typeof ref[1] !== "string"
      )
        return null;
      id = ref[1];
    } catch {
      return null;
    }
  }
  return (
    presentations[id.toLowerCase() as keyof typeof presentations] ??
    presentations[
      model.displayName.toLowerCase() as keyof typeof presentations
    ] ??
    null
  );
}
