import { callGlide } from "../lib/daemon";

type Input = {
  /** Exact name of the Apple Shortcut to run. */
  name: string;
  /** Optional text input passed to the shortcut. */
  input?: string;
};

export default async function runShortcut(input: Input) {
  const res = await callGlide<{ message: string }>("shortcut", {
    name: input.name,
    ...(input.input ? { input: input.input } : {}),
  });
  return res.message;
}
