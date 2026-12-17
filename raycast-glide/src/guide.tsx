import { LaunchProps, showHUD } from "@raycast/api";
import { callGlide } from "./lib/daemon";
import { AgentRunResponse } from "./lib/types";

export default async function GuideCommand(props: LaunchProps<{ arguments: { target: string } }>) {
  try {
    const res = await callGlide<AgentRunResponse>("guide", { target: props.arguments.target });
    await showHUD(res.summary || `Highlighted ${props.arguments.target}`);
  } catch (err) {
    await showHUD(`Glide error: ${err instanceof Error ? err.message : String(err)}`);
  }
}
