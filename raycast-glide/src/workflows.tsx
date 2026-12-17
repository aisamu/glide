import {
  Action,
  ActionPanel,
  Form,
  Icon,
  List,
  showHUD,
  showToast,
  Toast,
  useNavigation,
} from "@raycast/api";
import { useEffect, useState } from "react";
import { callGlide } from "./lib/daemon";
import { AgentRunResponse, SavedWorkflow } from "./lib/types";

export default function WorkflowsCommand() {
  const [items, setItems] = useState<SavedWorkflow[]>([]);
  const [loading, setLoading] = useState(true);
  const { push } = useNavigation();

  async function load() {
    setLoading(true);
    try {
      const list = await callGlide<SavedWorkflow[]>("workflows.list");
      setItems(list);
    } catch (e) {
      await showToast({ style: Toast.Style.Failure, title: "Failed to load workflows", message: String(e) });
    } finally {
      setLoading(false);
    }
  }

  useEffect(() => {
    void load();
  }, []);

  async function runWorkflow(wf: SavedWorkflow) {
    const res = await callGlide<AgentRunResponse>("do", { text: wf.trigger, autoApprove: true });
    await showHUD(res.summary);
  }

  async function remove(wf: SavedWorkflow) {
    await callGlide("workflows.delete", { id: wf.id });
    await load();
  }

  return (
    <List isLoading={loading} searchBarPlaceholder="Search zero-token workflows…">
      {items.map((wf) => (
        <List.Item
          key={wf.id}
          icon={Icon.Bolt}
          title={wf.name}
          subtitle={wf.description || wf.steps.join(" → ")}
          accessories={[{ tag: wf.trigger }, { text: `${wf.steps.length} steps` }]}
          actions={
            <ActionPanel>
              <Action title="Run Workflow" icon={Icon.Play} onAction={() => runWorkflow(wf)} />
              <Action
                title="New Workflow"
                icon={Icon.Plus}
                shortcut={{ modifiers: ["cmd"], key: "n" }}
                onAction={() => push(<NewWorkflowForm onSaved={load} />)}
              />
              <Action title="Delete Workflow" icon={Icon.Trash} style={Action.Style.Destructive} onAction={() => remove(wf)} />
            </ActionPanel>
          }
        />
      ))}
    </List>
  );
}

function NewWorkflowForm({ onSaved }: { onSaved: () => Promise<void> }) {
  const { pop } = useNavigation();
  async function handleSubmit(values: { name: string; trigger: string; description: string; steps: string }) {
    const steps = values.steps
      .split("\n")
      .map((s) => s.trim())
      .filter(Boolean);
    await callGlide("workflows.save", {
      name: values.name,
      trigger: values.trigger,
      description: values.description,
      steps,
    });
    await onSaved();
    pop();
  }

  return (
    <Form
      actions={
        <ActionPanel>
          <Action.SubmitForm title="Save Workflow" onSubmit={handleSubmit} />
        </ActionPanel>
      }
    >
      <Form.TextField id="name" title="Name" placeholder="Find on Page" />
      <Form.TextField id="trigger" title="Trigger Phrase" placeholder="find on page" />
      <Form.TextField id="description" title="Description" placeholder="Optional description" />
      <Form.TextArea
        id="steps"
        title="DSL Steps (one per line)"
        placeholder={'press cmd+f\ntype "{{arg}}"\npress return'}
      />
    </Form>
  );
}
