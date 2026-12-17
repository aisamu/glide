import { callGlide } from "../lib/daemon";
import { AgentRunResponse } from "../lib/types";

type Input = {
  /** Control label or `#N` index to highlight without clicking. */
  target: string;
};

export default async function desktopGuide(input: Input) {
  const res = await callGlide<AgentRunResponse>("guide", { target: input.target });
  return res.summary;
}
