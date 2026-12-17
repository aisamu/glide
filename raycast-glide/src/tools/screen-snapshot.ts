import { callGlide } from "../lib/daemon";

type Input = {
  /** Also run Apple Vision OCR (on-device Neural Engine). Defaults to false for speed. */
  ocr?: boolean;
};

/**
 * Returns a compact, numbered list of visible macOS controls using Accessibility (and optional OCR).
 * Sends zero pixels to the model.
 */
export default async function screenSnapshot(input: Input) {
  const res = await callGlide<{ digest: string; durationMs: number }>("snapshot", {
    ocr: Boolean(input.ocr),
  });
  return `${res.digest}\n\n[captured in ${res.durationMs.toFixed(1)} ms, 0 pixels]`;
}
