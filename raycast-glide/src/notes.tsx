import { Action, ActionPanel, Form, Icon, List, showToast, Toast, useNavigation } from "@raycast/api";
import { useEffect, useState } from "react";
import { callGlide } from "./lib/daemon";
import { AppNote } from "./lib/types";

export default function NotesCommand() {
  const [notes, setNotes] = useState<AppNote[]>([]);
  const [loading, setLoading] = useState(true);
  const { push } = useNavigation();

  async function load() {
    setLoading(true);
    try {
      setNotes(await callGlide<AppNote[]>("notes.list"));
    } catch (e) {
      await showToast({ style: Toast.Style.Failure, title: "Failed to load notes", message: String(e) });
    } finally {
      setLoading(false);
    }
  }

  useEffect(() => {
    void load();
  }, []);

  async function remove(id: string) {
    await callGlide("notes.delete", { id });
    await load();
  }

  return (
    <List isLoading={loading} searchBarPlaceholder="Search per-app private notes…">
      {notes.map((n) => (
        <List.Item
          key={n.id}
          icon={Icon.Document}
          title={n.note}
          accessories={[{ tag: n.appName }]}
          actions={
            <ActionPanel>
              <Action
                title="Add Note"
                icon={Icon.Plus}
                shortcut={{ modifiers: ["cmd"], key: "n" }}
                onAction={() => push(<AddNoteForm onSaved={load} />)}
              />
              <Action title="Delete Note" icon={Icon.Trash} style={Action.Style.Destructive} onAction={() => remove(n.id)} />
            </ActionPanel>
          }
        />
      ))}
      <List.EmptyView
        icon={Icon.Document}
        title="No App Notes"
        description="Notes are sent only while that app is active (max 5 per app) and never disable confirmations."
        actions={
          <ActionPanel>
            <Action title="Add Note" icon={Icon.Plus} onAction={() => push(<AddNoteForm onSaved={load} />)} />
          </ActionPanel>
        }
      />
    </List>
  );
}

function AddNoteForm({ onSaved }: { onSaved: () => Promise<void> }) {
  const { pop } = useNavigation();
  async function handleSubmit(values: { app: string; note: string }) {
    await callGlide("notes.add", { app: values.app.trim(), note: values.note.trim() });
    await onSaved();
    pop();
  }
  return (
    <Form
      actions={
        <ActionPanel>
          <Action.SubmitForm title="Save Note" onSubmit={handleSubmit} />
        </ActionPanel>
      }
    >
      <Form.TextField id="app" title="App Name" placeholder="Mail" />
      <Form.TextArea id="note" title="Instruction" placeholder="Sign emails with 'Best, Sam'" />
    </Form>
  );
}
