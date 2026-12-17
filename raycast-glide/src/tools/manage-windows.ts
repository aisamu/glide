import { callGlide } from "../lib/daemon";

type Input = {
  /** Target layout: left, right, top, bottom, top-left, top-right, bottom-left, bottom-right, left-third, center-third, right-third, left-two-thirds, right-two-thirds, center, maximize, almost-maximize, next-display. */
  layout: string;
  /** Optional app name (defaults to frontmost window). */
  app?: string;
};

export default async function manageWindows(input: Input) {
  const res = await callGlide<{ message: string }>("tile", {
    layout: input.layout,
    ...(input.app ? { app: input.app } : {}),
  });
  return res.message;
}
