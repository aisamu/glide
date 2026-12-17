import { Action, ActionPanel, closeMainWindow, Color, Icon, List, showHUD } from "@raycast/api";
import { useEffect, useState } from "react";
import { callGlide } from "./lib/daemon";
import { ScreenElement } from "./lib/types";

interface NumbersResult {
  summary: string;
  elements: ScreenElement[];
  appName: string;
}

export default function NumbersCommand() {
  const [loading, setLoading] = useState(true);
  const [data, setData] = useState<NumbersResult | null>(null);
  const [error, setError] = useState<string | null>(null);

  async function refresh() {
    setLoading(true);
    try {
      const r = await callGlide<NumbersResult>("numbers", { show: true });
      setData(r);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setLoading(false);
    }
  }

  useEffect(() => {
    void refresh();
    return () => {
      void callGlide("numbers", { show: false }, { autoStart: false }).catch(() => {});
    };
  }, []);

  async function clickElement(el: ScreenElement) {
    await callGlide("numbers", { show: false }, { autoStart: false }).catch(() => {});
    await closeMainWindow();
    const res = await callGlide<{ message: string }>("approve", { command: `click #${el.index}` });
    await showHUD(res.message);
  }

  async function highlightElement(el: ScreenElement) {
    await callGlide("guide", { target: `#${el.index}` });
    await showHUD(`Highlighted #${el.index} (${el.label})`);
  }

  return (
    <List isLoading={loading} searchBarPlaceholder="Filter by hint number, label, or role…">
      {error && <List.Item icon={{ source: Icon.ExclamationMark, tintColor: Color.Red }} title={error} />}
      <List.Section title={data?.appName || "Visible Controls"} subtitle={`${data?.elements.length ?? 0} controls`}>
        {(data?.elements ?? []).map((el) => (
          <List.Item
            key={`${el.index}-${el.fingerprint}`}
            keywords={[String(el.index), `#${el.index}`, el.role, el.label, el.source]}
            title={`#${el.index}  ${el.label || "(unlabeled)"}`}
            subtitle={el.isSecure ? "••••••" : el.value}
            accessories={[
              { tag: el.role.replace(/^AX/, "") },
              { tag: { value: el.source === "visionOCR" ? "OCR" : "AX", color: el.source === "visionOCR" ? Color.Purple : Color.Blue } },
            ]}
            actions={
              <ActionPanel>
                <Action title={`Click #${el.index}`} icon={Icon.Mouse} onAction={() => clickElement(el)} />
                <Action title="Highlight Only" icon={Icon.BullsEye} onAction={() => highlightElement(el)} />
                <Action title="Refresh Controls" icon={Icon.ArrowClockwise} onAction={refresh} />
                <Action
                  title="Hide Numbers"
                  icon={Icon.EyeDisabled}
                  onAction={() => callGlide("numbers", { show: false })}
                />
              </ActionPanel>
            }
          />
        ))}
      </List.Section>
    </List>
  );
}
