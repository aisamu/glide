import { callGlide } from "../lib/daemon";
import { ScreenElement } from "../lib/types";

type Input = {
  /** Label or visible text of the UI control to find. */
  query: string;
};

export default async function desktopFind(input: Input) {
  const res = await callGlide<{ found: boolean; unique: boolean; usedOCR: boolean; element: ScreenElement | null }>(
    "find",
    { query: input.query },
  );
  if (!res.found || !res.element) {
    return `No control matching "${input.query}" was found.`;
  }
  const el = res.element;
  return `Found #${el.index} ${el.role} "${el.label}" at (${Math.round(el.frame.x + el.frame.width / 2)}, ${Math.round(el.frame.y + el.frame.height / 2)}) via ${res.usedOCR ? "Vision OCR" : "Accessibility"} (${res.unique ? "unique" : "multiple matches"}).`;
}
