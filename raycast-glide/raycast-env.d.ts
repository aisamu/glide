/// <reference types="@raycast/api">

/* 🚧 🚧 🚧
 * This file is auto-generated from the extension's manifest.
 * Do not modify manually. Instead, update the `package.json` file.
 * 🚧 🚧 🚧 */

/* eslint-disable @typescript-eslint/ban-types */

type ExtensionPreferences = {
  /** Glide CLI Path - Path to the `glide` binary (defaults to ~/.local/bin/glide or Glide.app). */
  "glideBinary": string,
  /** Daemon Socket Path - Unix domain socket path for sub-millisecond IPC. */
  "socketPath": string,
  /** Default Delegation Mode - Controls how much autonomy Glide has when executing commands. */
  "defaultMode": "review" | "guide" | "assist" | "background" | "drive" | "dry-run",
  /** Model Provider Override - Optional vendor:model override (e.g. ollama:qwen3.5:4b, gemini:gemini-3.5-flash-lite, anthropic:claude-haiku-5-5, claude-cli:haiku, fake:demo). */
  "providerOverride": string
}

/** Preferences accessible in all the extension's commands */
declare type Preferences = ExtensionPreferences

declare namespace Preferences {
  /** Preferences accessible in the `do` command */
  export type Do = ExtensionPreferences & {}
  /** Preferences accessible in the `ask` command */
  export type Ask = ExtensionPreferences & {}
  /** Preferences accessible in the `guide` command */
  export type Guide = ExtensionPreferences & {}
  /** Preferences accessible in the `numbers` command */
  export type Numbers = ExtensionPreferences & {}
  /** Preferences accessible in the `voice` command */
  export type Voice = ExtensionPreferences & {}
  /** Preferences accessible in the `tile` command */
  export type Tile = ExtensionPreferences & {}
  /** Preferences accessible in the `workflows` command */
  export type Workflows = ExtensionPreferences & {}
  /** Preferences accessible in the `notes` command */
  export type Notes = ExtensionPreferences & {}
  /** Preferences accessible in the `doctor` command */
  export type Doctor = ExtensionPreferences & {}
  /** Preferences accessible in the `stop` command */
  export type Stop = ExtensionPreferences & {}
  /** Preferences accessible in the `menu-bar` command */
  export type MenuBar = ExtensionPreferences & {}
}

declare namespace Arguments {
  /** Arguments passed to the `do` command */
  export type Do = {
  /** e.g. click Submit, scroll down, tile Safari left */
  "instruction": string
}
  /** Arguments passed to the `ask` command */
  export type Ask = {
  /** What is on this screen? */
  "question": string
}
  /** Arguments passed to the `guide` command */
  export type Guide = {
  /** e.g. Export button */
  "target": string
}
  /** Arguments passed to the `numbers` command */
  export type Numbers = {}
  /** Arguments passed to the `voice` command */
  export type Voice = {}
  /** Arguments passed to the `tile` command */
  export type Tile = {}
  /** Arguments passed to the `workflows` command */
  export type Workflows = {}
  /** Arguments passed to the `notes` command */
  export type Notes = {}
  /** Arguments passed to the `doctor` command */
  export type Doctor = {}
  /** Arguments passed to the `stop` command */
  export type Stop = {}
  /** Arguments passed to the `menu-bar` command */
  export type MenuBar = {}
}

