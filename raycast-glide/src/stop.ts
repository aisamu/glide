import { showHUD } from "@raycast/api";
import { callGlide } from "./lib/daemon";

export default async function StopCommand() {
  try {
    await callGlide("stop", {}, { autoStart: false });
    await showHUD("Glide stopped");
  } catch {
    await showHUD("Glide is not running");
  }
}
