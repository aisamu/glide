import { Action, Tool } from "@raycast/api";
import { callGlide } from "../lib/daemon";
import { AgentRunResponse } from "../lib/types";

type Input = {
  /** Glide DSL line or natural command, e.g. `click #4`, `scroll down`, `menu "File > Export"`. */
  command: string;
  /** Execution mode (defaults to `background` so your cursor stays free). */
  mode?: "guide" | "assist" | "background" | "drive" | "dry-run";
};

const RISKY_REGEX = /\b(send|submit|delete|remove|trash|pay|purchase|buy|checkout|publish|post|share|upload|approve|quit|rm\s+-r|sudo|cmd\+q)\b/i;

export const confirmation: Tool.Confirmation<Input> = async (input) => {
  if (!RISKY_REGEX.test(input.command) && input.mode !== "drive") {
    return undefined;
  }
  return {
    style: Action.Style.Destructive,
    message: "Glide is about to run a sensitive desktop command.",
    info: [
      { name: "Command", value: input.command },
      { name: "Mode", value: input.mode ?? "background" },
    ],
  };
};

export default async function desktopAct(input: Input) {
  const res = await callGlide<AgentRunResponse>("do", {
    text: input.command,
    mode: input.mode ?? "background",
    autoApprove: true,
  });
  if (res.pendingCommand) {
    return `Requires confirmation: ${res.pendingReason} (pending: \`${res.pendingCommand}\`)`;
  }
  return `${res.summary} [${res.totalMs.toFixed(1)} ms, ${res.totalInputTokens + res.totalOutputTokens} tok]`;
}
