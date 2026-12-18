import { getPreferenceValues } from "@raycast/api";
import { execFile, spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);

export interface GlidePreferences {
  glideBinary?: string;
  socketPath?: string;
  defaultMode?: string;
  providerOverride?: string;
}

export function expandHome(p: string): string {
  if (p.startsWith("~/")) return path.join(os.homedir(), p.slice(2));
  return p;
}

export function resolveSocketPath(): string {
  const prefs = getPreferenceValues<GlidePreferences>();
  return expandHome(prefs.socketPath?.trim() || "~/Library/Caches/dev.glide/daemon.sock");
}

export function resolveBinaryPath(): string {
  const prefs = getPreferenceValues<GlidePreferences>();
  const candidates = [
    prefs.glideBinary?.trim(),
    "~/.local/bin/glide",
    "~/Applications/Glide.app/Contents/Resources/bin/glide",
    "/Applications/Glide.app/Contents/Resources/bin/glide",
    "/opt/homebrew/bin/glide",
    "/usr/local/bin/glide",
  ]
    .filter((v): v is string => Boolean(v))
    .map(expandHome);

  for (const c of candidates) {
    if (existsSync(c)) return c;
  }
  return expandHome(prefs.glideBinary?.trim() || "~/.local/bin/glide");
}

function resolveAppBundle(): string | null {
  const candidates = ["~/Applications/Glide.app", "/Applications/Glide.app"].map(expandHome);
  for (const c of candidates) {
    if (existsSync(c)) return c;
  }
  return null;
}

interface RawResponse<T> {
  id: string;
  ok: boolean;
  result?: T;
  error?: string;
}

interface PendingCall {
  resolve: (value: RawResponse<unknown>) => void;
  reject: (err: Error) => void;
  timer: NodeJS.Timeout;
}

// Persistent keep-alive AF_UNIX socket pool (eliminates per-RPC connect() overhead).
let pooledSocket: net.Socket | null = null;
let pooledPath = "";
let pooledBuffer = "";
const pendingCalls = new Map<string, PendingCall>();

function resetPool(err?: Error) {
  if (pooledSocket) {
    pooledSocket.removeAllListeners();
    pooledSocket.destroy();
    pooledSocket = null;
  }
  pooledBuffer = "";
  const error = err ?? new Error("Glide daemon socket closed");
  for (const [, p] of pendingCalls) {
    clearTimeout(p.timer);
    p.reject(error);
  }
  pendingCalls.clear();
}

function getPooledSocket(socketPath: string): Promise<net.Socket> {
  if (pooledSocket && !pooledSocket.destroyed && pooledPath === socketPath) {
    return Promise.resolve(pooledSocket);
  }
  resetPool();
  return new Promise((resolve, reject) => {
    const sock = net.createConnection(socketPath);
    sock.setNoDelay(true);
    sock.once("error", (err) => {
      resetPool(err);
      reject(err);
    });
    sock.once("connect", () => {
      pooledSocket = sock;
      pooledPath = socketPath;
      pooledBuffer = "";
      sock.on("data", (chunk) => {
        pooledBuffer += chunk.toString("utf8");
        let nl = pooledBuffer.indexOf("\n");
        while (nl !== -1) {
          const line = pooledBuffer.slice(0, nl);
          pooledBuffer = pooledBuffer.slice(nl + 1);
          try {
            const parsed = JSON.parse(line) as RawResponse<unknown>;
            const entry = pendingCalls.get(parsed.id);
            if (entry) {
              clearTimeout(entry.timer);
              pendingCalls.delete(parsed.id);
              entry.resolve(parsed);
            }
          } catch {
            // ignore malformed line
          }
          nl = pooledBuffer.indexOf("\n");
        }
      });
      sock.on("error", (err) => resetPool(err));
      sock.on("close", () => resetPool());
      sock.unref();
      resolve(sock);
    });
  });
}

async function sendSocket<T>(method: string, params: Record<string, unknown>, socketPath: string, timeoutMs = 45000): Promise<RawResponse<T>> {
  const sock = await getPooledSocket(socketPath);
  const id = randomUUID();
  return new Promise<RawResponse<T>>((resolve, reject) => {
    const timer = setTimeout(() => {
      pendingCalls.delete(id);
      reject(new Error(`Glide daemon timed out after ${timeoutMs}ms`));
    }, timeoutMs);
    pendingCalls.set(id, {
      resolve: (v) => resolve(v as RawResponse<T>),
      reject,
      timer,
    });
    sock.write(JSON.stringify({ id, method, params }) + "\n", (err) => {
      if (err) {
        clearTimeout(timer);
        pendingCalls.delete(id);
        resetPool(err);
        reject(err);
      }
    });
  });
}

async function tryLaunchDaemon(): Promise<void> {
  const app = resolveAppBundle();
  if (app) {
    const child = spawn("/usr/bin/open", ["-gj", app], { detached: true, stdio: "ignore" });
    child.unref();
    return;
  }
  const bin = resolveBinaryPath();
  if (existsSync(bin)) {
    const child = spawn(bin, ["serve"], { detached: true, stdio: "ignore" });
    child.unref();
  }
}

/**
 * Calls the local Glide daemon over AF_UNIX (<1 ms IPC).
 * Auto-launches Glide.app / `glide serve` if not running, and falls back to one-shot `glide rpc`.
 */
export async function callGlide<T = unknown>(
  method: string,
  params: Record<string, unknown> = {},
  options: { timeoutMs?: number; autoStart?: boolean } = {},
): Promise<T> {
  const socketPath = resolveSocketPath();
  const timeoutMs = options.timeoutMs ?? 45000;
  const autoStart = options.autoStart ?? true;

  const attempt = async (): Promise<T> => {
    let outbound = params;
    if (method === "approve" && typeof params.uiKey !== "string") {
      try {
        const keyPath = path.join(path.dirname(socketPath), "ui.key");
        const uiKey = readFileSync(keyPath, "utf8").trim();
        if (uiKey) outbound = { ...params, uiKey };
      } catch {
        // daemon will reject if ui.key is required
      }
    }
    const resp = await sendSocket<T>(method, outbound, socketPath, timeoutMs);
    if (!resp.ok) throw new Error(resp.error || `Glide RPC '${method}' failed`);
    return resp.result as T;
  };

  try {
    return await attempt();
  } catch {
    if (autoStart) {
      await tryLaunchDaemon();
      for (let i = 0; i < 8; i++) {
        await new Promise((r) => setTimeout(r, 120));
        try {
          return await attempt();
        } catch {
          // wait for socket bind
        }
      }
    }
    // Fallback to one-shot `glide rpc` so commands work even without a running daemon.
    const bin = resolveBinaryPath();
    if (!existsSync(bin)) {
      throw new Error(
        `Glide daemon is not running and binary was not found at ${bin}. Run \`cd apps/glide && make install\` first.`,
      );
    }
    const { stdout } = await execFileAsync(bin, ["rpc", method, "--params", JSON.stringify(params)], {
      timeout: timeoutMs,
      maxBuffer: 8 * 1024 * 1024,
    });
    const parsed = JSON.parse(stdout.trim()) as RawResponse<T>;
    if (!parsed.ok) throw new Error(parsed.error || `Glide RPC '${method}' failed`);
    return parsed.result as T;
  }
}
