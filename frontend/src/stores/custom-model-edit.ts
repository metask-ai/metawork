import type { CustomProviderView, Protocol } from "../contracts/contracts.ts";

/**
 * The edit of one user-added model: what the Models settings ask for and
 * what the models feature, which sends its commands, answers. Both sides
 * read these, so they live here (plan §3.4).
 */
export type ModelEditPart = "address" | "api_key" | "model_id" | "image_input";
export type CustomModelEditInput = {
  providerId: string;
  expectedProviderRevision: string;
  expectedCatalogGeneration: string;
  modelId: string;
  nextModelId: string;
  /** The model's image input as the user now declares it; null is unknown. */
  imageInput: boolean | null;
  protocol: Protocol;
  endpoint: string;
  apiKey: string;
};
export type CustomModelEditResult = {
  accepted: boolean;
  applied: ModelEditPart[];
  source: CustomProviderView | null;
  modelId: string;
  reviewRequired: boolean;
};
