import { Icon, MenuBarExtra, open } from "@raycast/api";
import { useEffect, useState } from "react";
import { callGlide } from "./lib/daemon";
import { DaemonStatus } from "./lib/types";

export default function MenuBarCommand() {
  const [status, setStatus] = useState<DaemonStatus | null>(null);
  const [loading, setLoading] = useState(true);

  useEffect(() => {
    callGlide<DaemonStatus>("status", {}, { autoStart: false, timeoutMs: 1500 })
      .then(setStatus)
      .catch(() => setStatus(null))
      .finally(() => setLoading(false));
  }, []);

  const title = status ? `${status.zeroTokenRuns}/${status.totalRuns}` : undefined;

  return (
    <MenuBarExtra icon={Icon.Airplane} title={title} isLoading={loading} tooltip="Glide Desktop Agent">
      <MenuBarExtra.Item title={status ? `Glide · ${status.mode}` : "Glide daemon offline"} />
      {status && (
        <MenuBarExtra.Item
          title={`Zero-token runs: ${status.zeroTokenRuns}/${status.totalRuns} (${status.totalTokens} tok total)`}
        />
      )}
      <MenuBarExtra.Separator />
      <MenuBarExtra.Item title="Do with Glide…" onAction={() => open("raycast://extensions/glide/glide/do")} />
      <MenuBarExtra.Item title="Toggle Voice & Overlay" onAction={() => callGlide("toggle_voice", { listen: true })} />
      <MenuBarExtra.Item title="Show Numbers" onAction={() => open("raycast://extensions/glide/glide/numbers")} />
      <MenuBarExtra.Item title="Stop Agent" onAction={() => callGlide("stop", {}, { autoStart: false })} />
      <MenuBarExtra.Separator />
      <MenuBarExtra.Item title="Doctor & Permissions" onAction={() => open("raycast://extensions/glide/glide/doctor")} />
    </MenuBarExtra>
  );
}
