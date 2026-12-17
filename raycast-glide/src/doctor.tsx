import { Action, ActionPanel, Color, Icon, List, open } from "@raycast/api";
import { useEffect, useState } from "react";
import { callGlide } from "./lib/daemon";
import { DoctorReport } from "./lib/types";

export default function DoctorCommand() {
  const [report, setReport] = useState<DoctorReport | null>(null);
  const [loading, setLoading] = useState(true);
  const [err, setErr] = useState<string | null>(null);

  async function load() {
    setLoading(true);
    setErr(null);
    try {
      setReport(await callGlide<DoctorReport>("doctor"));
    } catch (e) {
      setErr(e instanceof Error ? e.message : String(e));
    } finally {
      setLoading(false);
    }
  }

  useEffect(() => {
    void load();
  }, []);

  const permRows = report
    ? [
        { key: "accessibility", title: "Accessibility", granted: report.permissions.accessibility, required: "Required for acting" },
        { key: "screenRecording", title: "Screen Recording", granted: report.permissions.screenRecording, required: "Required for OCR / vision" },
        { key: "microphone", title: "Microphone", granted: report.permissions.microphone, required: "Optional (voice)" },
        { key: "speechRecognition", title: "Speech Recognition", granted: report.permissions.speechRecognition, required: "Optional (on-device STT)" },
        { key: "inputMonitoring", title: "Input Monitoring", granted: report.permissions.inputMonitoring, required: "Optional (Esc-Esc stop)" },
      ]
    : [];

  return (
    <List isLoading={loading}>
      {err && (
        <List.Item
          icon={{ source: Icon.ExclamationMark, tintColor: Color.Red }}
          title={err}
          actions={
            <ActionPanel>
              <Action title="Retry" onAction={load} />
            </ActionPanel>
          }
        />
      )}
      {report && (
        <>
          <List.Section title="Permissions">
            {permRows.map((p) => (
              <List.Item
                key={p.key}
                icon={{ source: p.granted ? Icon.CheckCircle : Icon.XMarkCircle, tintColor: p.granted ? Color.Green : Color.Orange }}
                title={p.title}
                subtitle={p.required}
                accessories={[{ tag: p.granted ? "Granted" : "Missing" }]}
                actions={
                  <ActionPanel>
                    {report.settingsURLs[p.key] && (
                      <Action title="Open System Settings" icon={Icon.Gear} onAction={() => open(report.settingsURLs[p.key])} />
                    )}
                    <Action.CopyToClipboard title="Copy TCC Reset Command" content="tccutil reset All dev.glide.Glide" />
                    <Action title="Refresh" icon={Icon.ArrowClockwise} onAction={load} />
                  </ActionPanel>
                }
              />
            ))}
          </List.Section>
          <List.Section title="Runtime & Models">
            <List.Item title="Active Provider" subtitle={report.provider} accessories={[{ tag: report.allowCloud ? "Cloud ON" : "Local Only" }]} />
            <List.Item
              title="Speech-to-Text"
              subtitle={`${report.sttEngine ?? "fluidaudio"} / ${report.sttModel ?? "ultra"}`}
              accessories={[{ tag: "Apple Neural Engine" }]}
            />
            <List.Item title="Hardware Profile" subtitle={report.hardwareProfile} accessories={[{ text: `Recommended: ${report.recommendedProvider}` }]} />
            <List.Item title="Ollama" accessories={[{ tag: report.ollamaInstalled ? "Installed" : "Not Found" }]} />
            <List.Item title="Delegation Mode" accessories={[{ tag: report.mode }]} />
            <List.Item title="Socket" subtitle={report.socketPath} />
          </List.Section>
          <List.Section title="API Keys (presence only)">
            {Object.entries(report.keys).map(([vendor, present]) => (
              <List.Item
                key={vendor}
                title={vendor}
                accessories={[{ tag: { value: present ? "Set" : "Not Set", color: present ? Color.Green : Color.SecondaryText } }]}
              />
            ))}
          </List.Section>
        </>
      )}
    </List>
  );
}
