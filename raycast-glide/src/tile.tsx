import { Action, ActionPanel, closeMainWindow, Icon, List, showHUD } from "@raycast/api";
import { callGlide } from "./lib/daemon";

const LAYOUTS = [
  { id: "left", title: "Left Half", icon: Icon.Sidebar },
  { id: "right", title: "Right Half", icon: Icon.AppWindowSidebarRight },
  { id: "top", title: "Top Half", icon: Icon.ArrowUp },
  { id: "bottom", title: "Bottom Half", icon: Icon.ArrowDown },
  { id: "top-left", title: "Top Left Quarter", icon: Icon.AppWindowGrid2x2 },
  { id: "top-right", title: "Top Right Quarter", icon: Icon.AppWindowGrid2x2 },
  { id: "bottom-left", title: "Bottom Left Quarter", icon: Icon.AppWindowGrid2x2 },
  { id: "bottom-right", title: "Bottom Right Quarter", icon: Icon.AppWindowGrid2x2 },
  { id: "left-third", title: "Left Third", icon: Icon.AppWindowGrid3x3 },
  { id: "center-third", title: "Center Third", icon: Icon.AppWindowGrid3x3 },
  { id: "right-third", title: "Right Third", icon: Icon.AppWindowGrid3x3 },
  { id: "left-two-thirds", title: "Left Two Thirds", icon: Icon.AppWindowGrid3x3 },
  { id: "right-two-thirds", title: "Right Two Thirds", icon: Icon.AppWindowGrid3x3 },
  { id: "center", title: "Center", icon: Icon.BullsEye },
  { id: "almost-maximize", title: "Almost Maximize", icon: Icon.Maximize },
  { id: "maximize", title: "Maximize", icon: Icon.Window },
  { id: "next-display", title: "Move to Next Display", icon: Icon.Monitor },
];

export default function TileCommand() {
  async function apply(layout: string) {
    await closeMainWindow();
    try {
      const r = await callGlide<{ message: string }>("tile", { layout });
      await showHUD(r.message);
    } catch (err) {
      await showHUD(`Tile failed: ${err instanceof Error ? err.message : String(err)}`);
    }
  }

  return (
    <List searchBarPlaceholder="Choose window layout…">
      {LAYOUTS.map((l) => (
        <List.Item
          key={l.id}
          icon={l.icon}
          title={l.title}
          subtitle={l.id}
          actions={
            <ActionPanel>
              <Action title={`Tile ${l.title}`} onAction={() => apply(l.id)} />
            </ActionPanel>
          }
        />
      ))}
    </List>
  );
}
