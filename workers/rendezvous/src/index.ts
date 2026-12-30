import { DurableObject } from "cloudflare:workers";
import { AlarmSchedule } from "./alarm";
import {
  SignalingRoom,
  publicPeer,
  validDirectEndpoint,
  validDirectEndpoints,
  validEndpointSignature,
  validPort,
  validPublicKey,
  validRelayHint,
  validWaitMs,
} from "./signaling";
import { handleBuildActivity } from "./build-activity";
export { BuildActivityRoom } from "./build-activity";

export { SignalingRoom };

/**
 * Bindings are generated from wrangler.jsonc into worker-configuration.d.ts.
 * Only `ENVIRONMENT` is refined here: `wrangler dev --var` and tests may
 * override the production value the configuration declares.
 */
type WorkerEnv = Omit<Cloudflare.Env, "ENVIRONMENT"> & {
  ENVIRONMENT: "production" | "development" | "test";
};

interface SocketAttachment {
  byteCount: number;
  connectedAt: number;
  lastActivityAt: number;
  messageCount: number;
  windowStartedAt: number;
  capabilityHash?: string;
  endpointHint?: string;
}

interface SignalRequest {
  token: string;
  publicKey: string;
  port?: number;
  directEndpoints?: string[];
  directEndpointsSignature?: string;
  relayHint?: string;
  waitMs?: number;
}

const MAX_BODY_BYTES = 4 * 1024;
const MAX_MESSAGE_BYTES = 1024 * 1024;
const MAX_BUFFERED_BYTES = 4 * 1024 * 1024;
const BACKPRESSURE_WARN_BYTES = 2 * 1024 * 1024;
const BACKPRESSURE_NOTICE_INTERVAL_MS = 1_000;
const MESSAGE_WINDOW_MS = 10_000;
const MAX_MESSAGES_PER_WINDOW = 2_000;
const MAX_BYTES_PER_WINDOW = 16 * 1024 * 1024;
const SOCKET_IDLE_MS = 10 * 60 * 1000;
const SOCKET_LIFETIME_MS = 4 * 60 * 60 * 1000;
const ATTACHMENT_PERSIST_INTERVAL_MS = 30_000;
const IDENTIFIER_RE = /^[A-Za-z0-9_-]+$/;
const RESERVED_CONTROL_TYPES = new Set(["peer-joined", "peer-left", "backpressure"]);

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "cache-control": "no-store",
      "content-type": "application/json",
    },
  });
}

function record(env: WorkerEnv, event: string): void {
  env.ABUSE_METRICS?.writeDataPoint({ blobs: [event], doubles: [1] });
}

function validIdentifier(value: unknown): value is string {
  if (
    typeof value !== "string" ||
    value.length < 32 ||
    value.length > 128 ||
    !IDENTIFIER_RE.test(value)
  ) {
    return false;
  }
  // Reject obviously human-chosen/repeated values. Clients must generate at
  // least 192 random bits and encode them as base64url.
  return new Set(value).size >= 8;
}

/**
 * Derive a best-effort Durable Object locationHint from Cloudflare's trusted
 * edge geolocation metadata so rooms, signaling pairs, and build monitors are
 * created close to their callers.
 */
export function locationHintForRequest(
  request: Request,
): DurableObjectNamespaceGetDurableObjectOptions | undefined {
  const cf = request.cf;
  if (!cf || typeof cf !== "object") return undefined;
  const continent = "continent" in cf ? cf.continent : undefined;
  if (!continent) return undefined;

  let locationHint: DurableObjectLocationHint | undefined;
  switch (continent) {
    case "NA": {
      const rawLongitude = "longitude" in cf ? cf.longitude : undefined;
      const longitude =
        rawLongitude !== undefined ? Number(rawLongitude) : Number.NaN;
      locationHint = Number.isFinite(longitude) && longitude > -95 ? "enam" : "wnam";
      break;
    }
    case "EU":
      locationHint = "weur";
      break;
    case "AS":
      locationHint = "apac";
      break;
    case "OC":
      locationHint = "oc";
      break;
    case "SA":
      locationHint = "sam";
      break;
    case "AF":
      locationHint = "afr";
      break;
    default:
      locationHint = undefined;
  }
  return locationHint ? { locationHint } : undefined;
}

/**
 * Reads an untrusted body without ever buffering more than MAX_BODY_BYTES: a
 * chunked request carries no content-length, so the declared-length check
 * alone would let request.text() allocate the whole body before any bound.
 * Returns null (and cancels the stream) as soon as the cap is crossed.
 */
async function readBoundedBody(
  stream: ReadableStream<Uint8Array> | null,
): Promise<Uint8Array | null> {
  if (stream === null) return new Uint8Array(0);
  const reader = stream.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > MAX_BODY_BYTES) {
        await reader.cancel("body too large");
        return null;
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return bytes;
}

async function readSignalBody(
  request: Request,
): Promise<SignalRequest | Response> {
  const declaredLength = Number(request.headers.get("content-length") ?? "0");
  if (!Number.isFinite(declaredLength) || declaredLength > MAX_BODY_BYTES) {
    return json({ error: "body too large" }, 413);
  }
  if (!request.headers.get("content-type")?.toLowerCase().startsWith("application/json")) {
    return json({ error: "content type must be application/json" }, 415);
  }

  let raw: string;
  try {
    const bytes = await readBoundedBody(request.body);
    if (bytes === null) {
      return json({ error: "body too large" }, 413);
    }
    raw = textDecoder.decode(bytes);
  } catch {
    return json({ error: "invalid request" }, 400);
  }

  let body: unknown;
  try {
    body = JSON.parse(raw);
  } catch {
    return json({ error: "invalid JSON" }, 400);
  }
  if (typeof body !== "object" || body === null || Array.isArray(body)) {
    return json({ error: "expected JSON object" }, 400);
  }
  return body as SignalRequest;
}

function trustedSource(request: Request, env: WorkerEnv): string | null {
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

async function digest(value: string): Promise<string> {
  const hash = await crypto.subtle.digest("SHA-256", textEncoder.encode(value));
  return Array.from(new Uint8Array(hash), (byte) =>
    byte.toString(16).padStart(2, "0"),
  ).join("");
}

function timingSafeEqualStrings(a: string, b: string): boolean {
  const aBytes = textEncoder.encode(a);
  const bBytes = textEncoder.encode(b);
  if (aBytes.byteLength !== bBytes.byteLength) return false;
  return crypto.subtle.timingSafeEqual(aBytes, bBytes);
}

async function allow(
  binding: RateLimit,
  values: readonly string[],
): Promise<boolean> {
  const key = await digest(values.join("\0"));
  return (await binding.limit({ key })).success;
}

function signalingStub(env: WorkerEnv, token: string, request: Request) {
  const options = locationHintForRequest(request);
  const id = env.SIGNALS.idFromName(token);
  return options ? env.SIGNALS.get(id, options) : env.SIGNALS.get(id);
}

function roomStub(env: WorkerEnv, code: string, request: Request) {
  const options = locationHintForRequest(request);
  const id = env.ROOMS.idFromName(code);
  return options ? env.ROOMS.get(id, options) : env.ROOMS.get(id);
}

function extractHeaderToken(
  request: Request,
  altHeaderName: string,
): { present: boolean; value: string | null } {
  const auth = request.headers.get("authorization");
  const alt = request.headers.get(altHeaderName);
  if (auth === null && alt === null) {
    return { present: false, value: null };
  }
  let fromAuth: string | null = null;
  if (auth !== null) {
    const match = auth.match(/^Bearer ([A-Za-z0-9_-]{32,128})$/);
    if (!match || !validIdentifier(match[1])) {
      return { present: true, value: null };
    }
    fromAuth = match[1];
  }
  let fromAlt: string | null = null;
  if (alt !== null) {
    const trimmed = alt.trim();
    if (!validIdentifier(trimmed)) {
      return { present: true, value: null };
    }
    fromAlt = trimmed;
  }
  if (fromAuth !== null && fromAlt !== null && fromAuth !== fromAlt) {
    return { present: true, value: null };
  }
  return { present: true, value: fromAuth ?? fromAlt };
}

function isReservedControlFrame(message: string): boolean {
  const trimmed = message.trimStart();
  if (!trimmed.startsWith("{")) return false;
  try {
    const parsed: unknown = JSON.parse(trimmed);
    if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
      return false;
    }
    const type = (parsed as Record<string, unknown>).type;
    return typeof type === "string" && RESERVED_CONTROL_TYPES.has(type);
  } catch {
    return false;
  }
}

async function handleRegister(request: Request, env: WorkerEnv): Promise<Response> {
  const source = trustedSource(request, env);
  if (!source) {
    record(env, "untrusted-source");
    return json({ error: "request source unavailable" }, 403);
  }
  const body = await readSignalBody(request);
  if (body instanceof Response) return body;
  if (!validIdentifier(body.token)) {
    return json({ error: "invalid token" }, 400);
  }
  if (!validPublicKey(body.publicKey)) {
    return json({ error: "invalid publicKey" }, 400);
  }
  if (!validPort(body.port)) {
    return json({ error: "invalid port" }, 400);
  }
  if (
    body.directEndpoints !== undefined &&
    !validDirectEndpoints(body.directEndpoints)
  ) {
    return json({ error: "invalid directEndpoints" }, 400);
  }
  if (
    body.directEndpointsSignature !== undefined &&
    !validEndpointSignature(body.directEndpointsSignature)
  ) {
    return json({ error: "invalid directEndpointsSignature" }, 400);
  }
  if (body.relayHint !== undefined && !validRelayHint(body.relayHint)) {
    return json({ error: "invalid relayHint" }, 400);
  }
  if (body.waitMs !== undefined && !validWaitMs(body.waitMs)) {
    return json({ error: "invalid waitMs" }, 400);
  }
  if (!(await allow(env.SIGNAL_RATE_LIMIT, ["register", source]))) {
    record(env, "signal-rate-limit");
    return json({ error: "rate limit exceeded" }, 429);
  }

  const result = await signalingStub(env, body.token, request).register({
    publicKey: body.publicKey,
    ip: source,
    port: body.port,
    directEndpoints: body.directEndpoints,
    directEndpointsSignature: body.directEndpointsSignature,
    relayHint: body.relayHint,
    waitMs: body.waitMs,
  });
  if (result.status === "full") {
    record(env, "signal-room-full");
    return json({ error: "token pair is full" }, 409);
  }
  if (result.peer === null) return new Response(null, { status: 204 });
  return json(publicPeer(result.peer));
}

async function handleGetPeer(request: Request, env: WorkerEnv): Promise<Response> {
  const source = trustedSource(request, env);
  if (!source) {
    record(env, "untrusted-source");
    return json({ error: "request source unavailable" }, 403);
  }
  const body = await readSignalBody(request);
  if (body instanceof Response) return body;
  if (!validIdentifier(body.token)) {
    return json({ error: "invalid token" }, 400);
  }
  if (!validPublicKey(body.publicKey)) {
    return json({ error: "invalid publicKey" }, 400);
  }
  if (body.waitMs !== undefined && !validWaitMs(body.waitMs)) {
    return json({ error: "invalid waitMs" }, 400);
  }
  if (!(await allow(env.SIGNAL_RATE_LIMIT, ["lookup", source]))) {
    record(env, "signal-rate-limit");
    return json({ error: "rate limit exceeded" }, 429);
  }

  const stub = signalingStub(env, body.token, request);
  const peer =
    body.waitMs && body.waitMs > 0
      ? await stub.waitForPeer(body.publicKey, body.waitMs)
      : await stub.getPeer(body.publicKey);
  if (peer === null) return new Response(null, { status: 204 });
  return json(publicPeer(peer));
}

async function handleSignalWebSocket(
  request: Request,
  env: WorkerEnv,
  url: URL,
): Promise<Response> {
  if (request.method !== "GET") {
    return json({ error: "method not allowed" }, 405);
  }
  if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
    return new Response("Expected a WebSocket upgrade\n", { status: 426 });
  }
  // Never accept pairing secrets in URL query parameters.
  if (url.searchParams.has("token") || url.searchParams.has("publicKey")) {
    return json({ error: "secrets must not be placed in the URL" }, 400);
  }
  const source = trustedSource(request, env);
  if (!source) {
    record(env, "untrusted-source");
    return json({ error: "request source unavailable" }, 403);
  }
  const extracted = extractHeaderToken(request, "X-Signal-Token");
  if (!extracted.present || extracted.value === null) {
    return json({ error: "invalid signaling token" }, 401);
  }
  if (!(await allow(env.SIGNAL_RATE_LIMIT, ["ws", source]))) {
    record(env, "signal-rate-limit");
    return json({ error: "rate limit exceeded" }, 429);
  }

  const headers = new Headers(request.headers);
  headers.delete("authorization");
  headers.delete("x-signal-token");
  headers.set("X-Observed-IP", source);
  const forwarded = new Request(request.url, {
    method: "GET",
    headers,
  });
  return signalingStub(env, extracted.value, request).fetch(forwarded);
}

/** A bounded, hibernatable two-party high-throughput binary WebSocket relay. */
export class RendezvousRoom extends DurableObject<WorkerEnv> {
  private readonly expiry = new AlarmSchedule(this.ctx.storage);
  private readonly attachments = new WeakMap<WebSocket, SocketAttachment>();
  private readonly persistedAt = new WeakMap<WebSocket, number>();
  private readonly lastBackpressureAt = new WeakMap<WebSocket, number>();
  private liveSockets: Set<WebSocket> | null = null;

  async fetch(request: Request): Promise<Response> {
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      return new Response("Expected a WebSocket upgrade", { status: 426 });
    }

    const now = Date.now();
    const active = this.activeSockets(now);
    if (active.length >= 2) {
      record(this.env, "websocket-room-full");
      return new Response("Room is full", { status: 409 });
    }

    const incomingCapabilityHash =
      request.headers.get("X-Room-Capability-Hash") ?? undefined;
    const incomingEndpointHint =
      request.headers.get("X-Endpoint-Hint") ?? undefined;

    if (active.length === 1) {
      const peerAttachment = this.attachment(active[0], now);
      const existingHash = peerAttachment.capabilityHash;
      const authMatches =
        existingHash === undefined && incomingCapabilityHash === undefined
          ? true
          : existingHash !== undefined &&
              incomingCapabilityHash !== undefined &&
              timingSafeEqualStrings(existingHash, incomingCapabilityHash);
      if (!authMatches) {
        record(this.env, "websocket-auth-failed");
        return new Response("Unauthorized", { status: 401 });
      }
    }

    const { 0: client, 1: server } = new WebSocketPair();
    this.ctx.acceptWebSocket(server);
    const initial: SocketAttachment = {
      byteCount: 0,
      connectedAt: now,
      lastActivityAt: now,
      messageCount: 0,
      windowStartedAt: now,
      ...(incomingCapabilityHash ? { capabilityHash: incomingCapabilityHash } : {}),
      ...(incomingEndpointHint ? { endpointHint: incomingEndpointHint } : {}),
    };
    this.attachments.set(server, initial);
    this.persistAttachment(server, initial, now);
    this.sockets().add(server);
    await this.armAlarm(now);

    if (active.length === 1) {
      const existingPeer = active[0];
      const existingHint = this.attachment(existingPeer, now).endpointHint;
      this.sendControl(existingPeer, {
        type: "peer-joined",
        ...(incomingEndpointHint ? { endpointHint: incomingEndpointHint } : {}),
      });
      this.sendControl(server, {
        type: "peer-joined",
        ...(existingHint ? { endpointHint: existingHint } : {}),
      });
    }
    return new Response(null, { status: 101, webSocket: client });
  }

  async webSocketMessage(
    sender: WebSocket,
    message: ArrayBuffer | string,
  ): Promise<void> {
    const now = Date.now();
    const attachment = this.attachment(sender, now);
    if (this.expired(attachment, now)) {
      record(this.env, "websocket-expired");
      this.forgetSocket(sender);
      sender.close(1008, "connection expired");
      return;
    }

    // Binary fast path: E2EE payloads travel as ArrayBuffer frames with zero
    // TextEncoder allocation or control-frame inspection.
    const isBinary = typeof message !== "string";
    const size = isBinary
      ? message.byteLength
      : textEncoder.encode(message).byteLength;
    if (size > MAX_MESSAGE_BYTES) {
      record(this.env, "websocket-message-too-large");
      this.forgetSocket(sender);
      sender.close(1009, "message too large");
      return;
    }

    if (now - attachment.windowStartedAt >= MESSAGE_WINDOW_MS) {
      attachment.windowStartedAt = now;
      attachment.messageCount = 0;
      attachment.byteCount = 0;
    }
    attachment.messageCount += 1;
    attachment.byteCount += size;
    attachment.lastActivityAt = now;

    if (attachment.messageCount > MAX_MESSAGES_PER_WINDOW) {
      record(this.env, "websocket-message-rate");
      this.forgetSocket(sender);
      sender.close(1008, "message rate exceeded");
      return;
    }
    if (attachment.byteCount > MAX_BYTES_PER_WINDOW) {
      record(this.env, "websocket-throughput-limit");
      this.forgetSocket(sender);
      sender.close(1013, "relay capacity exceeded");
      return;
    }

    // Reserve text control frames exclusively for the relay so peers cannot
    // inject spoofed peer-joined / peer-left / backpressure messages.
    if (!isBinary && isReservedControlFrame(message)) {
      record(this.env, "websocket-control-spoof");
      this.forgetSocket(sender);
      sender.close(1003, "reserved control frame");
      return;
    }

    // Persist attachment periodically (at most every 30s) rather than on every
    // frame so post-hibernation/eviction wakeups keep fresh activity windows
    // without paying per-message DO attachment serialization.
    const lastPersisted = this.persistedAt.get(sender) ?? attachment.connectedAt;
    if (now - lastPersisted >= ATTACHMENT_PERSIST_INTERVAL_MS) {
      this.persistAttachment(sender, attachment, now);
    }

    for (const peer of this.sockets()) {
      if (peer === sender) continue;
      const peerAttachment = this.attachment(peer, now);
      if (this.expired(peerAttachment, now)) {
        record(this.env, "websocket-expired");
        this.forgetSocket(peer);
        peer.close(1008, "connection expired");
        continue;
      }
      const bufferedAmount =
        (peer as WebSocket & { bufferedAmount?: number }).bufferedAmount ?? 0;
      const projected = bufferedAmount + size;
      if (projected > MAX_BUFFERED_BYTES) {
        record(this.env, "websocket-backpressure");
        this.sendControl(sender, {
          type: "backpressure",
          action: "receiver-closed",
          bufferedBytes: projected,
          limitBytes: MAX_BUFFERED_BYTES,
        });
        this.forgetSocket(peer);
        peer.close(1013, "receiver overloaded");
        return;
      }
      if (projected > BACKPRESSURE_WARN_BYTES) {
        const lastNotice = this.lastBackpressureAt.get(sender) ?? 0;
        if (now - lastNotice >= BACKPRESSURE_NOTICE_INTERVAL_MS) {
          this.lastBackpressureAt.set(sender, now);
          this.sendControl(sender, {
            type: "backpressure",
            action: "slow-down",
            bufferedBytes: projected,
            limitBytes: MAX_BUFFERED_BYTES,
          });
        }
      }
      try {
        peer.send(message);
      } catch {
        this.forgetSocket(peer);
        peer.close(1011, "relay unavailable");
      }
    }
    // No alarm re-arm here: a message only moves lastActivityAt forward, so
    // the already-armed (earlier) alarm is still safe — when it fires, alarm()
    // re-checks liveness and re-arms at the later deadline.
  }

  async webSocketClose(sender: WebSocket): Promise<void> {
    this.forgetSocket(sender);
    this.notifyPeerLeft(sender);
    await this.armAlarm(Date.now());
  }

  async webSocketError(sender: WebSocket): Promise<void> {
    record(this.env, "websocket-error");
    this.forgetSocket(sender);
    this.notifyPeerLeft(sender);
    await this.armAlarm(Date.now());
  }

  async alarm(): Promise<void> {
    const now = Date.now();
    // Refresh from runtime in alarm() so hibernation / abnormal drops stay authoritative.
    this.liveSockets = new Set(this.ctx.getWebSockets());
    const active = this.activeSockets(now);
    for (const socket of active) {
      const attachment = this.attachment(socket, now);
      const lastPersisted = this.persistedAt.get(socket);
      if (lastPersisted === undefined || lastPersisted < attachment.lastActivityAt) {
        this.persistAttachment(socket, attachment, now);
      }
    }
    await this.expiry.replace(this.alarmDeadline(now, active));
  }

  private sockets(): Set<WebSocket> {
    if (this.liveSockets === null) {
      this.liveSockets = new Set(this.ctx.getWebSockets());
    }
    return this.liveSockets;
  }

  private attachment(socket: WebSocket, now: number): SocketAttachment {
    const cached = this.attachments.get(socket);
    if (cached !== undefined) return cached;
    const stored = socket.deserializeAttachment() as Partial<SocketAttachment> | null;
    const hydrated: SocketAttachment = {
      byteCount: stored?.byteCount ?? 0,
      connectedAt: stored?.connectedAt ?? now,
      lastActivityAt: stored?.lastActivityAt ?? now,
      messageCount: stored?.messageCount ?? 0,
      windowStartedAt: stored?.windowStartedAt ?? now,
      ...(stored?.capabilityHash ? { capabilityHash: stored.capabilityHash } : {}),
      ...(stored?.endpointHint ? { endpointHint: stored.endpointHint } : {}),
    };
    this.attachments.set(socket, hydrated);
    this.persistedAt.set(socket, hydrated.lastActivityAt);
    return hydrated;
  }

  private persistAttachment(
    socket: WebSocket,
    attachment: SocketAttachment,
    now: number,
  ): void {
    socket.serializeAttachment(attachment);
    this.persistedAt.set(socket, now);
  }

  private forgetSocket(socket: WebSocket): void {
    this.liveSockets?.delete(socket);
    this.attachments.delete(socket);
    this.persistedAt.delete(socket);
    this.lastBackpressureAt.delete(socket);
  }

  private expired(attachment: SocketAttachment, now: number): boolean {
    return (
      now - attachment.lastActivityAt >= SOCKET_IDLE_MS ||
      now - attachment.connectedAt >= SOCKET_LIFETIME_MS
    );
  }

  private activeSockets(now: number): WebSocket[] {
    const active: WebSocket[] = [];
    for (const socket of Array.from(this.sockets())) {
      const attachment = this.attachment(socket, now);
      if (!this.expired(attachment, now)) {
        active.push(socket);
        continue;
      }
      record(this.env, "websocket-expired");
      this.forgetSocket(socket);
      socket.close(1008, "connection expired");
    }
    return active;
  }

  private async armAlarm(now: number): Promise<void> {
    await this.expiry.require(this.alarmDeadline(now));
  }

  private alarmDeadline(
    now: number,
    active: WebSocket[] = this.activeSockets(now),
  ): number | null {
    const deadlines = active.map((socket) => {
      const attachment = this.attachment(socket, now);
      return Math.min(
        attachment.lastActivityAt + SOCKET_IDLE_MS,
        attachment.connectedAt + SOCKET_LIFETIME_MS,
      );
    });
    return deadlines.length === 0 ? null : Math.min(...deadlines);
  }

  private notifyPeerLeft(sender: WebSocket): void {
    const text = JSON.stringify({ type: "peer-left" });
    for (const socket of this.sockets()) {
      if (socket === sender) continue;
      try {
        socket.send(text);
      } catch {
        // The next event/alarm prunes a peer that vanished mid-send.
      }
    }
  }

  private sendControl(socket: WebSocket, message: Record<string, unknown>): void {
    try {
      socket.send(JSON.stringify(message));
    } catch {
      // The next event/alarm prunes a peer that vanished mid-send.
    }
  }
}

export default {
  async fetch(request: Request, env: WorkerEnv): Promise<Response> {
    const url = new URL(request.url);

    if (url.pathname.startsWith("/live-activities/")) {
      return handleBuildActivity(request, env, locationHintForRequest(request));
    }

    if (url.pathname === "/healthz") {
      return new Response("ok\n", {
        headers: { "content-type": "text/plain" },
      });
    }

    if (url.pathname === "/register") {
      if (request.method !== "POST") {
        return json({ error: "method not allowed" }, 405);
      }
      return handleRegister(request, env);
    }
    if (url.pathname === "/get-peer") {
      if (request.method !== "POST") {
        return json({ error: "method not allowed" }, 405);
      }
      return handleGetPeer(request, env);
    }
    if (url.pathname === "/signal/ws") {
      return handleSignalWebSocket(request, env, url);
    }

    const segments = url.pathname.split("/").filter(Boolean);
    const code =
      segments.length === 2 && segments[0] === "room"
        ? segments[1]
        : undefined;
    if (!validIdentifier(code)) {
      return new Response("Invalid room code\n", { status: 400 });
    }

    const source = trustedSource(request, env);
    if (!source) {
      record(env, "untrusted-source");
      return new Response("Request source unavailable\n", { status: 403 });
    }

    const capability = extractHeaderToken(request, "X-Room-Capability");
    if (capability.present && capability.value === null) {
      record(env, "websocket-auth-failed");
      return new Response("Invalid room capability\n", { status: 401 });
    }

    const endpointHint = request.headers.get("X-Endpoint-Hint")?.trim();
    if (endpointHint !== undefined && endpointHint !== "" && !validDirectEndpoint(endpointHint)) {
      return new Response("Invalid endpoint hint\n", { status: 400 });
    }

    if (!(await allow(env.CONNECTION_RATE_LIMIT, [source]))) {
      record(env, "websocket-connection-rate");
      return new Response("Rate limit exceeded\n", { status: 429 });
    }

    const headers = new Headers(request.headers);
    headers.delete("authorization");
    headers.delete("x-room-capability");
    headers.delete("x-room-capability-hash");
    if (capability.value !== null) {
      headers.set("X-Room-Capability-Hash", await digest(capability.value));
    }
    if (endpointHint) {
      headers.set("X-Endpoint-Hint", endpointHint);
    } else {
      headers.delete("x-endpoint-hint");
    }
    const forwarded = new Request(request.url, {
      method: request.method,
      headers,
    });
    return roomStub(env, code, request).fetch(forwarded);
  },
} satisfies ExportedHandler<WorkerEnv>;
