import { Action, ActionPanel, Detail, getPreferenceValues, Icon, LaunchProps } from "@raycast/api";
import { useEffect, useState } from "react";
import { callGlide, GlidePreferences } from "./lib/daemon";
import { AgentRunResponse, tierLabel } from "./lib/types";

export default function AskCommand(props: LaunchProps<{ arguments: { question: string } }>) {
  const prefs = getPreferenceValues<GlidePreferences>();
  const [loading, setLoading] = useState(true);
  const [res, setRes] = useState<AgentRunResponse | null>(null);
  const [err, setErr] = useState<string | null>(null);

  async function ask(forceVision = false) {
    setLoading(true);
    setErr(null);
    try {
      const r = await callGlide<AgentRunResponse>("ask", {
        question: props.arguments.question,
        ...(prefs.providerOverride?.trim() ? { provider: prefs.providerOverride.trim() } : {}),
        forceVision,
      });
      setRes(r);
    } catch (e) {
      setErr(e instanceof Error ? e.message : String(e));
    } finally {
      setLoading(false);
    }
  }

  useEffect(() => {
    void ask(false);
  }, []);

  const markdown = err ? `**Error:** ${err}` : res ? res.summary : "Reading screen via Accessibility + Vision OCR…";

  return (
    <Detail
      isLoading={loading}
      markdown={markdown}
      metadata={
        res ? (
          <Detail.Metadata>
            <Detail.Metadata.Label title="Tier" text={tierLabel(res.tier)} />
            <Detail.Metadata.Label title="Pixels Sent" text={res.sentImage ? "Yes (ROI/JPEG)" : "No (0 pixels)"} />
            <Detail.Metadata.Label title="Tokens" text={`${res.totalInputTokens} in / ${res.totalOutputTokens} out`} />
            <Detail.Metadata.Label title="Latency" text={`${res.totalMs.toFixed(0)} ms`} />
          </Detail.Metadata>
        ) : undefined
      }
      actions={
        <ActionPanel>
          {res && <Action.CopyToClipboard content={res.summary} />}
          <Action title="Retry with Vision Screenshot" icon={Icon.Eye} onAction={() => ask(true)} />
        </ActionPanel>
      }
    />
  );
}
