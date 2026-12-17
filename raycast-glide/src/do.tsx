import {
  Action,
  ActionPanel,
  Color,
  getPreferenceValues,
  Icon,
  LaunchProps,
  List,
  showToast,
  Toast,
} from "@raycast/api";
import { useEffect, useState } from "react";
import { callGlide, GlidePreferences } from "./lib/daemon";
import { AgentRunResponse, DelegationMode, tierLabel } from "./lib/types";

interface Args {
  instruction?: string;
}

export default function DoCommand(props: LaunchProps<{ arguments: Args }>) {
  const prefs = getPreferenceValues<GlidePreferences>();
  const [query, setQuery] = useState(props.arguments.instruction ?? "");
  const [mode, setMode] = useState<DelegationMode>((prefs.defaultMode as DelegationMode) || "review");
  const [loading, setLoading] = useState(false);
  const [result, setResult] = useState<AgentRunResponse | null>(null);
  const [error, setError] = useState<string | null>(null);

  async function runInstruction(text: string, autoApprove = false, forceVision = false) {
    const clean = text.trim();
    if (!clean) return;
    setLoading(true);
    setError(null);
    try {
      const res = await callGlide<AgentRunResponse>("do", {
        text: clean,
        mode,
        ...(prefs.providerOverride?.trim() ? { provider: prefs.providerOverride.trim() } : {}),
        autoApprove,
        forceVision,
      });
      setResult(res);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      setError(msg);
      await showToast({ style: Toast.Style.Failure, title: "Glide failed", message: msg });
    } finally {
      setLoading(false);
    }
  }

  async function approvePending(command: string) {
    setLoading(true);
    try {
      const step = await callGlide<{ ok: boolean; message: string }>("approve", { command });
      await showToast({
        style: step.ok ? Toast.Style.Success : Toast.Style.Failure,
        title: step.ok ? "Executed" : "Aborted",
        message: step.message,
      });
      if (result) {
        setResult({ ...result, summary: step.message, pendingCommand: undefined, pendingReason: undefined });
      }
    } catch (err) {
      await showToast({ style: Toast.Style.Failure, title: "Approve failed", message: String(err) });
    } finally {
      setLoading(false);
    }
  }

  useEffect(() => {
    if (props.arguments.instruction?.trim()) {
      void runInstruction(props.arguments.instruction);
    }
  }, []);

  return (
    <List
      isLoading={loading}
      searchText={query}
      onSearchTextChange={setQuery}
      searchBarPlaceholder="Tell Glide what to do (e.g. click Submit, scroll down, tile left)…"
      searchBarAccessory={
        <List.Dropdown tooltip="Delegation Mode" value={mode} onChange={(v) => setMode(v as DelegationMode)}>
          <List.Dropdown.Item title="Review" value="review" />
          <List.Dropdown.Item title="Guide (Show Only)" value="guide" />
          <List.Dropdown.Item title="Assist" value="assist" />
          <List.Dropdown.Item title="Background" value="background" />
          <List.Dropdown.Item title="Drive" value="drive" />
          <List.Dropdown.Item title="Dry Run" value="dry-run" />
        </List.Dropdown>
      }
    >
      {query.trim().length > 0 && (
        <List.Section title="Run">
          <List.Item
            icon={{ source: Icon.Play, tintColor: Color.Orange }}
            title={`Run: "${query.trim()}"`}
            subtitle={`Mode: ${mode}`}
            actions={
              <ActionPanel>
                <Action title="Run" icon={Icon.Play} onAction={() => runInstruction(query)} />
                <Action
                  title="Run & Auto-Approve"
                  icon={Icon.CheckCircle}
                  shortcut={{ modifiers: ["cmd"], key: "return" }}
                  onAction={() => runInstruction(query, true)}
                />
                <Action
                  title="Run with Vision (ROI)"
                  icon={Icon.Eye}
                  shortcut={{ modifiers: ["cmd", "shift"], key: "v" }}
                  onAction={() => runInstruction(query, false, true)}
                />
              </ActionPanel>
            }
          />
        </List.Section>
      )}

      {error && (
        <List.Section title="Error">
          <List.Item icon={{ source: Icon.ExclamationMark, tintColor: Color.Red }} title={error} />
        </List.Section>
      )}

      {result && (
        <List.Section
          title="Result"
          subtitle={`${tierLabel(result.tier)} · ${result.totalMs.toFixed(1)} ms · ${result.totalInputTokens + result.totalOutputTokens} tok · ${result.sentImage ? "image" : "0 pixels"}`}
        >
          <List.Item
            icon={{
              source: result.pendingCommand ? Icon.Shield : Icon.CheckCircle,
              tintColor: result.pendingCommand ? Color.Yellow : Color.Green,
            }}
            title={result.summary}
            subtitle={result.pendingCommand ? `Pending: ${result.pendingCommand}` : undefined}
            actions={
              <ActionPanel>
                {result.pendingCommand && (
                  <Action
                    title="Allow Once"
                    icon={Icon.Check}
                    onAction={() => approvePending(result.pendingCommand!)}
                  />
                )}
                <Action.CopyToClipboard title="Copy Summary" content={result.summary} />
                <Action
                  title="Stop & Clear Overlay"
                  icon={Icon.Stop}
                  shortcut={{ modifiers: ["cmd"], key: "." }}
                  onAction={() => callGlide("stop")}
                />
              </ActionPanel>
            }
          />
          {result.steps.map((s, i) => (
            <List.Item
              key={`${i}-${s.command}`}
              icon={s.ok ? Icon.Dot : Icon.XMarkCircle}
              title={s.command}
              subtitle={s.message}
              accessories={[
                { tag: tierLabel(s.tier) },
                ...(s.usedBackgroundAX ? [{ tag: { value: "BG AX", color: Color.Blue } }] : []),
                { text: `${s.latencyMs.toFixed(1)} ms` },
              ]}
            />
          ))}
        </List.Section>
      )}

      {!result && !query.trim() && (
        <List.EmptyView
          icon={Icon.Airplane}
          title="Ready to Glide"
          description="Type a command like `scroll down`, `tile left`, `click Submit`, `show numbers`, or `confetti`. Zero tokens for local tiers."
        />
      )}
    </List>
  );
}
