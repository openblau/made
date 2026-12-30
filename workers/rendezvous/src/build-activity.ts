import { DurableObject } from "cloudflare:workers";

// These fields deliberately match BuildActivityState's Swift Codable keys.
export interface BuildState {
  status: string;
  conclusion?: string | null;
  startedAt?: number | null;
  finishedAt?: number | null;
  checkedAt: number;
}

export type AllowedBundleId = "app.blau.copilot" | "app.blau.plotter";

export interface Registration {
  token: string;
  environment: "sandbox" | "production";
  runKey: string;
  bundleId?: AllowedBundleId;
  app?: string;
}

interface Monitor {
  token: string;
  environment: "sandbox" | "production";
  runKey: string;
  bundleId: AllowedBundleId;
  expiresAt: number;
  revision: number;
  latest?: BuildState;
  pending?: BuildState;
  ended: boolean;
  failures: number;
  nextAttempt: number;
  lastTimestamp: number;
  lastDeliveredAt: number;
}

type PushEnv = Pick<Cloudflare.Env, "APNS_KEY_ID" | "APNS_TEAM_ID" | "APNS_PRIVATE_KEY">;
type BuildRoomEnv = Omit<Cloudflare.Env, "ENVIRONMENT"> & {
  ENVIRONMENT: "production" | "development" | "test";
};
type RouteEnv = PushEnv &
  Pick<Cloudflare.Env, "BUILD_ACTIVITIES" | "BUILD_ACTIVITY_RATE_LIMIT"> & {
    ENVIRONMENT?: "production" | "development" | "test";
  };

const MAX_AGE = 8 * 60 * 60 * 1000;
const MAX_BODY = 4096;
const MAX_APNS_ERROR_BODY = 1024;
const APNS_JWT_TTL_SECONDS = 50 * 60;
const MIN_LIVE_UPDATE_INTERVAL_MS = 1_000;
const DEFAULT_BUNDLE_ID: AllowedBundleId = "app.blau.copilot";
const RUN_KEY = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\/[1-9][0-9]*\/[1-9][0-9]*$/;
const STATUS = new Set(["queued", "requested", "pending", "waiting", "in_progress", "completed"]);
const CONCLUSION = new Set([
  "success",
  "failure",
  "neutral",
  "cancelled",
  "skipped",
  "timed_out",
  "action_required",
  "startup_failure",
  "stale",
]);
const ALLOWED_BUNDLE_IDS = new Set<string>(["app.blau.copilot", "app.blau.plotter"]);
const APP_BUNDLE_ALIASES: Record<string, AllowedBundleId> = {
  "app.blau.copilot": "app.blau.copilot",
  "app.blau.plotter": "app.blau.plotter",
  walkie: "app.blau.copilot",
  copilot: "app.blau.plotter",
};
const REGISTRATION_KEYS = new Set(["token", "environment", "runKey", "bundleId", "app"]);

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();

// Isolate-scoped APNs provider key and JWT cache (app-wide signing credentials,
// never per-request state). Keyed by SHA-256 fingerprint of key ID + team ID +
// private key so rotated keys or isolated test environments never collide.
interface CachedSigningKey {
  fingerprint: string;
  cryptoKey: CryptoKey;
}
interface CachedProviderJwt {
  fingerprint: string;
  token: string;
  issuedAt: number;
}
let isolateSigningKey: CachedSigningKey | null = null;
let isolateProviderJwt: CachedProviderJwt | null = null;

function object(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function hasPushCredentials(env: PushEnv): boolean {
  return Boolean(env.APNS_KEY_ID && env.APNS_TEAM_ID && env.APNS_PRIVATE_KEY);
}

export function resolveBundleId(
  bundleId: unknown,
  app: unknown,
): AllowedBundleId | null {
  let resolvedFromBundle: AllowedBundleId | undefined;
  let resolvedFromApp: AllowedBundleId | undefined;

  if (bundleId !== undefined) {
    if (typeof bundleId !== "string" || !ALLOWED_BUNDLE_IDS.has(bundleId)) {
      return null;
    }
    resolvedFromBundle = bundleId as AllowedBundleId;
  }
  if (app !== undefined) {
    if (typeof app !== "string") return null;
    const mapped = APP_BUNDLE_ALIASES[app.toLowerCase()];
    if (!mapped) return null;
    resolvedFromApp = mapped;
  }
  if (
    resolvedFromBundle !== undefined &&
    resolvedFromApp !== undefined &&
    resolvedFromBundle !== resolvedFromApp
  ) {
    return null;
  }
  return resolvedFromBundle ?? resolvedFromApp ?? DEFAULT_BUNDLE_ID;
}

export function validState(value: unknown, now = Date.now() / 1000): value is BuildState {
  if (!object(value) || typeof value.status !== "string" || !STATUS.has(value.status)) return false;
  if (typeof value.checkedAt !== "number" || !Number.isFinite(value.checkedAt) || value.checkedAt > now + 30 || value.checkedAt < now - 300) return false;
  if (value.conclusion != null && (typeof value.conclusion !== "string" || !CONCLUSION.has(value.conclusion))) return false;
  for (const key of ["startedAt", "finishedAt"]) {
    const date = value[key];
    if (date != null && (typeof date !== "number" || !Number.isFinite(date) || date < 0 || date > now + 30)) return false;
  }
  if (typeof value.startedAt === "number" && typeof value.finishedAt === "number" && value.finishedAt < value.startedAt) return false;
  if (value.status !== "completed" && (value.finishedAt != null || value.conclusion != null)) return false;
  return Object.keys(value).every(key => ["status", "conclusion", "startedAt", "finishedAt", "checkedAt"].includes(key));
}

function validRegistration(value: unknown): value is Registration {
  if (!object(value)) return false;
  if (!Object.keys(value).every((key) => REGISTRATION_KEYS.has(key))) return false;
  if (
    typeof value.token !== "string" ||
    !/^[0-9a-f]{64,1024}$/.test(value.token) ||
    value.token.length % 2 !== 0
  ) {
    return false;
  }
  if (!["sandbox", "production"].includes(String(value.environment))) return false;
  if (
    typeof value.runKey !== "string" ||
    value.runKey.length >= 300 ||
    !RUN_KEY.test(value.runKey)
  ) {
    return false;
  }
  return resolveBundleId(value.bundleId, value.app) !== null;
}

function response(status: number): Response {
  return new Response(null, { status, headers: { "cache-control": "no-store" } });
}

async function digest(value: string): Promise<string> {
  const bytes = await crypto.subtle.digest("SHA-256", textEncoder.encode(value));
  return Array.from(new Uint8Array(bytes), byte => byte.toString(16).padStart(2, "0")).join("");
}

function trustedSource(request: Request, env: RouteEnv): string | null {
  const edgeAddress = request.headers.get("CF-Connecting-IP")?.trim();
  if (edgeAddress) return edgeAddress;

  if (env.ENVIRONMENT !== "development" && env.ENVIRONMENT !== "test") {
    return null;
  }
  const hostname = new URL(request.url).hostname;
  return ["localhost", "127.0.0.1", "::1"].includes(hostname)
    ? "local-development"
    : null;
}

async function body(request: Request): Promise<unknown> {
  if (
    !request.headers
      .get("content-type")
      ?.toLowerCase()
      .startsWith("application/json")
  ) {
    throw new Error("content type");
  }
  const reader = request.body?.getReader();
  if (!reader) throw new Error("body missing");
  const chunks: Uint8Array[] = [];
  let size = 0;
  try {
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      size += value.length;
      if (size > MAX_BODY) { await reader.cancel(); throw new Error("body too large"); }
      chunks.push(value);
    }
  } finally { reader.releaseLock(); }
  const bytes = new Uint8Array(size);
  let offset = 0;
  for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.length; }
  return JSON.parse(textDecoder.decode(bytes));
}

async function readApnsReason(result: Response): Promise<string | undefined> {
  if (result.status !== 400 || result.body === null) {
    await result.body?.cancel();
    return undefined;
  }
  const reader = result.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > MAX_APNS_ERROR_BODY) {
        await reader.cancel("apns error body too large");
        return undefined;
      }
      chunks.push(value);
    }
  } catch {
    return undefined;
  } finally {
    reader.releaseLock();
  }
  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  try {
    const parsed: unknown = JSON.parse(textDecoder.decode(bytes));
    if (object(parsed) && typeof parsed.reason === "string" && parsed.reason.length <= 64) {
      return parsed.reason;
    }
  } catch {
    // Ignore non-JSON error responses.
  }
  return undefined;
}

export async function handleBuildActivity(
  request: Request,
  env: RouteEnv,
  stubOptions?: DurableObjectNamespaceGetDurableObjectOptions,
): Promise<Response> {
  if (request.method !== "POST") return response(405);
  const operation = new URL(request.url).pathname.split("/").pop();
  if (!["register", "update", "end"].includes(operation ?? "")) return response(404);
  // The random 256-bit capability is generated on the phone, sent to its paired Mac
  // through authenticated sync, and never appears in URLs, responses, or logs.
  const capability = request.headers.get("authorization")?.match(/^Bearer ([0-9a-f]{64})$/)?.[1];
  if (!capability) return response(401);
  const source = trustedSource(request, env);
  if (!source) return response(403);
  const key = await digest(capability);
  for (const limitKey of [await digest(`build-ip:${source}`), key]) {
    if (!(await env.BUILD_ACTIVITY_RATE_LIMIT.limit({ key: limitKey })).success) return response(429);
  }
  if (!hasPushCredentials(env)) return response(503);
  let input: unknown;
  try { input = await body(request); } catch { return response(400); }
  const stub = stubOptions
    ? env.BUILD_ACTIVITIES.getByName(key, stubOptions)
    : env.BUILD_ACTIVITIES.getByName(key);
  if (operation === "register") {
    if (!validRegistration(input)) return response(400);
    return response(await stub.register(input));
  }
  if (!object(input) || typeof input.runKey !== "string" || !RUN_KEY.test(input.runKey)) return response(400);
  if (operation === "end") return response(await stub.end(input.runKey));
  if (!validState(input.state)) return response(400);
  return response(await stub.update(input.runKey, input.state));
}

function base64url(bytes: Uint8Array): string {
  return btoa(String.fromCharCode(...bytes)).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
}

async function signingFingerprint(env: PushEnv): Promise<string> {
  return digest(`${env.APNS_KEY_ID}\0${env.APNS_TEAM_ID}\0${env.APNS_PRIVATE_KEY}`);
}

async function importSigningKey(env: PushEnv, fingerprint: string): Promise<CryptoKey> {
  if (isolateSigningKey !== null && isolateSigningKey.fingerprint === fingerprint) {
    return isolateSigningKey.cryptoKey;
  }
  const pem = env.APNS_PRIVATE_KEY.replaceAll("\\n", "\n").replace(/-----[^-]+-----|\s/g, "");
  const cryptoKey = await crypto.subtle.importKey(
    "pkcs8",
    Uint8Array.from(atob(pem), c => c.charCodeAt(0)),
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"],
  );
  isolateSigningKey = { fingerprint, cryptoKey };
  return cryptoKey;
}

export async function providerToken(env: PushEnv, issuedAt: number): Promise<string> {
  const fingerprint = await signingFingerprint(env);
  const key = await importSigningKey(env, fingerprint);
  const encode = (value: unknown) => base64url(textEncoder.encode(JSON.stringify(value)));
  const message = `${encode({ alg: "ES256", kid: env.APNS_KEY_ID })}.${encode({ iss: env.APNS_TEAM_ID, iat: issuedAt })}`;
  const signature = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, textEncoder.encode(message));
  return `${message}.${base64url(new Uint8Array(signature))}`;
}

export async function cachedProviderToken(env: PushEnv, nowSeconds: number): Promise<string> {
  const fingerprint = await signingFingerprint(env);
  if (
    isolateProviderJwt !== null &&
    isolateProviderJwt.fingerprint === fingerprint &&
    nowSeconds >= isolateProviderJwt.issuedAt &&
    nowSeconds - isolateProviderJwt.issuedAt < APNS_JWT_TTL_SECONDS
  ) {
    return isolateProviderJwt.token;
  }
  const token = await providerToken(env, nowSeconds);
  isolateProviderJwt = { fingerprint, token, issuedAt: nowSeconds };
  return token;
}

export function pushPayload(state: BuildState, timestamp: number) {
  const completed = state.status === "completed";
  return { aps: {
    timestamp, event: completed ? "end" : "update", "content-state": state,
    ...(completed ? { "dismissal-date": timestamp + 15 * 60 } : { "stale-date": Math.floor(state.checkedAt + 120) }),
  } };
}

export class BuildActivityRoom extends DurableObject<BuildRoomEnv> {
  constructor(ctx: DurableObjectState, env: BuildRoomEnv) {
    super(ctx, env);
    this.ctx.storage.sql.exec("CREATE TABLE IF NOT EXISTS monitor (key TEXT PRIMARY KEY, value TEXT NOT NULL)");
  }

  private read<T>(key: string): T | undefined {
    const row = this.ctx.storage.sql.exec<{ value: string }>("SELECT value FROM monitor WHERE key = ?", key).toArray()[0];
    return row ? JSON.parse(row.value) as T : undefined;
  }
  private write(key: string, value: unknown): void {
    this.ctx.storage.sql.exec("INSERT OR REPLACE INTO monitor VALUES (?, ?)", key, JSON.stringify(value));
  }

  async register(input: Registration): Promise<number> {
    const bundleId = resolveBundleId(input.bundleId, input.app);
    if (bundleId === null) return 400;
    const current = this.read<Monitor>("monitor");
    if (current && (current.ended || current.expiresAt <= Date.now())) return 410;
    if (current && current.runKey !== input.runKey) return 409;
    const hasExplicitBundle = input.bundleId !== undefined || input.app !== undefined;
    const currentBundleId = current?.bundleId ?? DEFAULT_BUNDLE_ID;
    if (current && hasExplicitBundle && currentBundleId !== bundleId) return 409;
    const monitor: Monitor = current
      ? {
          ...current,
          token: input.token,
          environment: input.environment,
          bundleId: currentBundleId,
          lastDeliveredAt: current.lastDeliveredAt ?? 0,
          revision: current.revision + 1,
        }
      : {
          token: input.token,
          environment: input.environment,
          runKey: input.runKey,
          bundleId,
          expiresAt: Date.now() + MAX_AGE,
          revision: 1,
          ended: false,
          failures: 0,
          nextAttempt: 0,
          lastTimestamp: 0,
          lastDeliveredAt: 0,
        };
    this.write("monitor", monitor);
    await this.schedule(monitor);
    return 204;
  }

  async update(runKey: string, state: BuildState): Promise<number> {
    const monitor = this.read<Monitor>("monitor");
    if (!monitor) return 404;
    if (monitor.ended || monitor.expiresAt <= Date.now()) return 410;
    if (monitor.runKey !== runKey) return 409;
    if (monitor.latest && (state.checkedAt <= monitor.latest.checkedAt || monitor.latest.status === "completed")) return 204;
    monitor.latest = state;
    monitor.pending = state;
    monitor.revision += 1;
    this.write("monitor", monitor);
    if (this.canDeliverImmediately(monitor, Date.now())) {
      await this.deliverPending(monitor);
    } else {
      await this.schedule(monitor);
    }
    return 202;
  }

  async end(runKey: string): Promise<number> {
    const monitor = this.read<Monitor>("monitor");
    if (!monitor) return 204;
    if (monitor.runKey !== runKey) return 409;
    if (monitor.ended || monitor.latest?.status === "completed") return 204;
    if (!monitor.latest) {
      monitor.ended = true;
      monitor.token = "";
      monitor.revision += 1;
      this.write("monitor", monitor);
      await this.schedule(monitor);
      return 204;
    }
    const nowSec = Date.now() / 1000;
    monitor.pending = {
      ...monitor.latest,
      status: "completed",
      conclusion: "cancelled",
      finishedAt: nowSec,
      checkedAt: nowSec,
    };
    monitor.latest = monitor.pending;
    monitor.revision += 1;
    this.write("monitor", monitor);
    if (this.canDeliverImmediately(monitor, Date.now())) {
      await this.deliverPending(monitor);
    } else {
      await this.schedule(monitor);
    }
    return 204;
  }

  async alarm(): Promise<void> {
    const monitor = this.read<Monitor>("monitor");
    if (!monitor || monitor.expiresAt <= Date.now()) {
      this.ctx.storage.sql.exec("DELETE FROM monitor");
      await this.ctx.storage.deleteAlarm();
      return;
    }
    const now = Date.now();
    if (!monitor.pending || monitor.nextAttempt > now) {
      await this.schedule(monitor);
      return;
    }
    await this.deliverPending(monitor);
  }

  private canDeliverImmediately(monitor: Monitor, now: number): boolean {
    if (!monitor.pending || !monitor.token || !hasPushCredentials(this.env)) {
      return false;
    }
    if (monitor.pending.status === "completed") {
      return true;
    }
    if (monitor.nextAttempt > now) {
      return false;
    }
    return now - (monitor.lastDeliveredAt ?? 0) >= MIN_LIVE_UPDATE_INTERVAL_MS;
  }

  private async deliverPending(monitor: Monitor): Promise<void> {
    if (!monitor.pending) {
      await this.schedule(monitor);
      return;
    }
    const timestamp = Math.max(Math.floor(Date.now() / 1000), monitor.lastTimestamp + 1);
    const bundleId = monitor.bundleId ?? DEFAULT_BUNDLE_ID;
    let status = 503;
    let apnsReason: string | undefined;
    if (hasPushCredentials(this.env) && monitor.token) {
      try {
        const authToken = await cachedProviderToken(this.env, timestamp);
        const host = monitor.environment === "sandbox" ? "api.sandbox.push.apple.com" : "api.push.apple.com";
        const result = await fetch(`https://${host}/3/device/${monitor.token}`, {
          method: "POST",
          signal: AbortSignal.timeout(15_000),
          headers: {
            authorization: `bearer ${authToken}`,
            "apns-topic": `${bundleId}.push-type.liveactivity`,
            "apns-push-type": "liveactivity",
            "apns-priority": monitor.pending.status === "completed" ? "10" : "5",
            "apns-expiration": String(
              monitor.pending.status === "completed"
                ? Math.floor(monitor.expiresAt / 1000)
                : timestamp + 120,
            ),
            "content-type": "application/json",
          },
          body: JSON.stringify(pushPayload(monitor.pending, timestamp)),
        });
        status = result.status;
        apnsReason = await readApnsReason(result);
      } catch {
        /* Retry without logging device tokens or provider credentials. */
      }
    }
    const current = this.read<Monitor>("monitor");
    if (!current || current.revision !== monitor.revision) {
      if (current) {
        if (status === 200 && !current.ended) {
          current.lastTimestamp = Math.max(current.lastTimestamp, timestamp);
          current.lastDeliveredAt = Date.now();
          this.write("monitor", current);
        }
        await this.schedule(current);
      }
      return;
    }
    const isTerminalTokenError =
      status === 410 || (status === 400 && apnsReason === "BadDeviceToken");
    if (status !== 200) {
      console.warn(
        JSON.stringify({
          event: "build_push_failed",
          status,
          ...(apnsReason ? { reason: apnsReason } : {}),
          retry: !isTerminalTokenError,
        }),
      );
    }
    if (status === 200 || isTerminalTokenError) {
      current.ended = isTerminalTokenError || current.pending?.status === "completed";
      current.pending = undefined;
      current.failures = 0;
      current.nextAttempt = 0;
      current.lastTimestamp = timestamp;
      if (status === 200) {
        current.lastDeliveredAt = Date.now();
      }
      if (current.ended) current.token = "";
    } else {
      current.failures += 1;
      current.nextAttempt = Date.now() + Math.min(300_000, 5_000 * 2 ** Math.min(current.failures, 6));
    }
    this.write("monitor", current);
    await this.schedule(current);
  }

  private async schedule(monitor: Monitor): Promise<void> {
    if (!monitor.pending) {
      await this.ctx.storage.setAlarm(monitor.expiresAt);
      return;
    }
    const nextThrottle = (monitor.lastDeliveredAt ?? 0) + MIN_LIVE_UPDATE_INTERVAL_MS;
    const next =
      monitor.nextAttempt > 0
        ? monitor.nextAttempt
        : Math.max(Date.now() + MIN_LIVE_UPDATE_INTERVAL_MS, nextThrottle);
    await this.ctx.storage.setAlarm(Math.min(next, monitor.expiresAt));
  }
}
