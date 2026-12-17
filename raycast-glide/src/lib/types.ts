export type DelegationMode = "guide" | "review" | "assist" | "background" | "drive" | "dry-run";

export interface ScreenRect {
  x: number;
  y: number;
  width: number;
  height: number;
}

export interface ScreenElement {
  index: number;
  fingerprint: string;
  role: string;
  label: string;
  value?: string;
  frame: ScreenRect;
  source: "accessibility" | "menuBar" | "visionOCR" | "practice" | "visual";
  isEnabled: boolean;
  isFocused: boolean;
  isSecure: boolean;
  confidence: number;
}

export interface AgentStepResult {
  tier: number;
  command: string;
  message: string;
  ok: boolean;
  requiresConfirmation: boolean;
  confirmationReason?: string;
  riskLevel?: "low" | "medium" | "high" | "critical";
  inputTokens: number;
  outputTokens: number;
  sentImage: boolean;
  usedBackgroundAX: boolean;
  latencyMs: number;
}

export interface AgentRunResponse {
  request: string;
  tier: number;
  mode: DelegationMode;
  summary: string;
  steps: AgentStepResult[];
  totalInputTokens: number;
  totalOutputTokens: number;
  sentImage: boolean;
  totalMs: number;
  pendingCommand?: string;
  pendingReason?: string;
}

export interface SavedWorkflow {
  id: string;
  name: string;
  trigger: string;
  description: string;
  steps: string[];
}

export interface AppNote {
  id: string;
  appName: string;
  note: string;
  createdAt: string;
}

export interface PermissionStatus {
  accessibility: boolean;
  screenRecording: boolean;
  microphone: boolean;
  speechRecognition: boolean;
  inputMonitoring: boolean;
}

export interface DoctorReport {
  permissions: PermissionStatus;
  settingsURLs: Record<string, string>;
  provider: string;
  sttEngine?: string;
  sttModel?: string;
  mode: DelegationMode;
  allowCloud: boolean;
  hardwareProfile: string;
  recommendedProvider: string;
  ollamaInstalled: boolean;
  keys: Record<string, boolean>;
  socketPath: string;
}

export interface DaemonStatus {
  version: string;
  provider: string;
  sttEngine?: string;
  sttModel?: string;
  mode: DelegationMode;
  allowCloud: boolean;
  hardwareProfile: string;
  permissions: PermissionStatus;
  zeroTokenRuns: number;
  totalRuns: number;
  totalTokens: number;
}

export const TIER_LABELS: Record<number, string> = {
  0: "T0 Grammar",
  1: "T1 Accessibility",
  2: "T2 macOS/Raycast",
  3: "T3 Vision OCR",
  4: "T4 Text DSL",
  5: "T5 ROI Vision",
  6: "T6 Live",
};

export function tierLabel(tier: number): string {
  return TIER_LABELS[tier] ?? `T${tier}`;
}
