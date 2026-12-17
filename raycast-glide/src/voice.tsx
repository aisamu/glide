import { closeMainWindow, showHUD } from "@raycast/api";
import { callGlide } from "./lib/daemon";

export default async function VoiceCommand() {
  await closeMainWindow();
  try {
    await callGlide("toggle_voice", { listen: true });
  } catch (err) {
    await showHUD(`Glide voice error: ${err instanceof Error ? err.message : String(err)}`);
  }
}
