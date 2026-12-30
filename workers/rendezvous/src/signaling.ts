import { DurableObject } from "cloudflare:workers";
import { AlarmSchedule } from "./alarm";

/**
 * Signaling / rendezvous Durable Object for UDP hole punching and direct
 * endpoint exchange. One instance per shared pairing `token`. It records at
 * most two distinct peers (a pair) so two devices that present the same token
 * can learn each other's public UDP endpoint (and optional signed direct
 * endpoint / relay hints) in 1 RTT without 1 Hz polling.
 *
 * The server is intentionally dumb about crypto: it only stores each peer's
 * long-term public key (opaque base64), the observed source IP, the UDP port
 * the peer reported, and optional bounded endpoint hints. It NEVER sees
 * plaintext, session keys, or the pairing secret used to derive the handshake.
 */

/** A registered peer in a token's pair. */
export interface Peer {
  /** Long-term Curve25519 public key, base64. Identifies the peer. */
  publicKey: string;
  /** Public IP observed by the edge (CF-Connecting-IP), not self-reported. */
  ip: string;
  /** UDP port the peer reported it is listening on. */
  port: number;
  /** Last registration time (ms epoch), used for TTL eviction. */
  updatedAt: number;
  /** Optional peer-advertised direct endpoints (e.g. Tailscale/LAN/IPv6). */
  directEndpoints?: string[];
  /** Optional signature covering directEndpoints for end-to-end verification. */
  directEndpointsSignature?: string;
  /** Optional relay room or region hint for fallback signaling. */
  relayHint?: string;
}

/** Public wire representation of a peer (excludes internal timestamps). */
export interface PublicPeer {
  publicKey: string;
  ip: string;
  port: number;
  directEndpoints?: string[];
  directEndpointsSignature?: string;
  relayHint?: string;
}

/** Input accepted by SignalingRoom.register(). */
export interface RegisterInput {
  publicKey: string;
  ip: string;
  port: number;
  directEndpoints?: string[];
  directEndpointsSignature?: string;
  relayHint?: string;
  waitMs?: number;
}

/** Persisted shape: the (<=2) peers keyed by their public key. */
type PeerMap = Record<string, Peer>;

interface SignalSocketAttachment {
  ip: string;
  publicKey: string | null;
  connectedAt: number;
}

interface PeerWaiter {
  publicKey: string;
  resolve: (peer: Peer | null) => void;
  timer: ReturnType<typeof setTimeout>;
}

/**
 * How long a registration stays valid. Stale peers are evicted on access or
 * by the expiry alarm so a long-dead device can't keep occupying a pair slot.
 */
export const PEER_TTL_MS = 5 * 60 * 1000;

/** Hard cap on distinct public keys per token: a pair, never a crowd. */
const MAX_PEERS_PER_TOKEN = 2;

/** Maximum long-poll wait duration (safely under Worker request limits). */
export const MAX_SIGNAL_WAIT_MS = 25_000;

const MAX_DIRECT_ENDPOINTS = 8;
const MAX_SIGNAL_WS_MESSAGE_BYTES = 4 * 1024;
const MAX_SIGNAL_SOCKETS = 4;
const MAX_WAITERS = 4;
const STORAGE_KEY = "peers";

const BASE64_RE = /^[A-Za-z0-9+/]+={0,2}$/;
const DIRECT_ENDPOINT_RE = /^[\x21-\x7e]{1,256}$/;
const SIGNATURE_RE = /^[A-Za-z0-9+/_-]{1,256}={0,2}$/;
const RELAY_HINT_RE = /^[A-Za-z0-9_.:/-]{1,128}$/;

const textEncoder = new TextEncoder();

export type RegistrationResult =
  | { status: "registered"; peer: Peer | null }
  | { status: "full" };

export function validPublicKey(value: unknown): value is string {
  if (typeof value !== "string" || value.length > 64 || !BASE64_RE.test(value)) {
    return false;
  }
  try {
    return Uint8Array.from(atob(value), (character) =>
      character.charCodeAt(0),
    ).byteLength === 32;
  } catch {
    return false;
  }
}

export function validPort(value: unknown): value is number {
  return (
    typeof value === "number" &&
    Number.isInteger(value) &&
    value >= 1 &&
    value <= 65_535
  );
}

export function validDirectEndpoint(value: unknown): value is string {
  return typeof value === "string" && DIRECT_ENDPOINT_RE.test(value);
}

export function validDirectEndpoints(value: unknown): value is string[] {
  return (
    Array.isArray(value) &&
    value.length <= MAX_DIRECT_ENDPOINTS &&
    value.every((entry) => validDirectEndpoint(entry))
  );
}

export function validEndpointSignature(value: unknown): value is string {
  return typeof value === "string" && SIGNATURE_RE.test(value);
}

export function validRelayHint(value: unknown): value is string {
  return typeof value === "string" && RELAY_HINT_RE.test(value);
}

export function validWaitMs(value: unknown): value is number {
  return (
    typeof value === "number" &&
    Number.isInteger(value) &&
    value >= 0 &&
    value <= MAX_SIGNAL_WAIT_MS
  );
}

export function publicPeer(peer: Peer): PublicPeer {
  return {
    publicKey: peer.publicKey,
    ip: peer.ip,
    port: peer.port,
    ...(peer.directEndpoints !== undefined
      ? { directEndpoints: peer.directEndpoints }
      : {}),
    ...(peer.directEndpointsSignature !== undefined
      ? { directEndpointsSignature: peer.directEndpointsSignature }
      : {}),
    ...(peer.relayHint !== undefined ? { relayHint: peer.relayHint } : {}),
  };
}

/**
 * The first instant at which `load` evicts every stored peer, or null when
 * nothing is stored. Eviction requires strictly more than `PEER_TTL_MS`.
 */
function cleanupDeadline(peers: PeerMap): number | null {
  const updates = Object.values(peers).map((peer) => peer.updatedAt);
  return updates.length === 0 ? null : Math.max(...updates) + PEER_TTL_MS + 1;
}

export class SignalingRoom extends DurableObject<unknown> {
  private readonly cleanup = new AlarmSchedule(this.ctx.storage);
  private peersCache: PeerMap | null = null;
  private readonly socketMeta = new WeakMap<WebSocket, SignalSocketAttachment>();
  private readonly waiters = new Set<PeerWaiter>();

  /**
   * Register (or refresh) a peer under this token. On success, returns the
   * OTHER peer if it is already present (or waits up to `waitMs` for it to
   * arrive). A third distinct key is rejected.
   */
  async register(input: RegisterInput): Promise<RegistrationResult> {
    const now = Date.now();
    const peers = await this.load(now);

    // Re-registration of a known key always refreshes in place (IP/port may
    // change as the device's NAT mapping moves) and never counts against the
    // cap.
    const existing = peers[input.publicKey];
    if (!existing && Object.keys(peers).length >= MAX_PEERS_PER_TOKEN) {
      return { status: "full" };
    }

    const peer: Peer = {
      publicKey: input.publicKey,
      ip: input.ip,
      port: input.port,
      updatedAt: now,
      ...(input.directEndpoints !== undefined
        ? { directEndpoints: input.directEndpoints }
        : {}),
      ...(input.directEndpointsSignature !== undefined
        ? { directEndpointsSignature: input.directEndpointsSignature }
        : {}),
      ...(input.relayHint !== undefined ? { relayHint: input.relayHint } : {}),
    };
    const nextPeers: PeerMap = { ...peers, [input.publicKey]: peer };
    // Persist first, cache second (DO durability invariant).
    await this.save(nextPeers);
    // Bound the lifetime of this DO's storage with an alarm so abandoned
    // tokens self-clean instead of lingering forever. A refresh only moves the
    // deadline later, so an already-scheduled earlier alarm is kept and
    // rearms itself when it fires.
    await this.cleanup.require(this.nextAlarmDeadline(nextPeers, now));

    this.notifyPeerArrived(peer);

    const other =
      Object.entries(nextPeers).find(
        ([publicKey]) => publicKey !== input.publicKey,
      )?.[1] ?? null;
    if (other !== null) {
      return { status: "registered", peer: other };
    }
    const waitMs =
      input.waitMs !== undefined && input.waitMs > 0
        ? Math.min(input.waitMs, MAX_SIGNAL_WAIT_MS)
        : 0;
    if (waitMs > 0) {
      const arrived = await this.awaitPeer(input.publicKey, waitMs);
      return { status: "registered", peer: arrived };
    }
    return { status: "registered", peer: null };
  }

  /**
   * Return the OTHER peer in this token's pair (the one whose public key is not
   * `publicKey`), or `null` if no such peer has registered yet.
   */
  async getPeer(publicKey: string): Promise<Peer | null> {
    const now = Date.now();
    const peers = await this.load(now);
    for (const [key, peer] of Object.entries(peers)) {
      if (key !== publicKey) return peer;
    }
    return null;
  }

  /**
   * Return the OTHER peer immediately if cached/present, or long-poll in memory
   * up to `waitMs` until the other peer calls `register()`.
   */
  async waitForPeer(publicKey: string, waitMs = 0): Promise<Peer | null> {
    const existing = await this.getPeer(publicKey);
    if (existing !== null || waitMs <= 0) return existing;
    return this.awaitPeer(publicKey, Math.min(waitMs, MAX_SIGNAL_WAIT_MS));
  }

  /**
   * Hibernatable WebSocket push endpoint for instant 1-RTT peer discovery.
   * Secrets are passed in headers (stripped by the edge Worker), never URLs.
   */
  async fetch(request: Request): Promise<Response> {
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      return new Response("Expected a WebSocket upgrade", { status: 426 });
    }
    const ip = request.headers.get("X-Observed-IP")?.trim();
    if (!ip) {
      return new Response("Request source unavailable", { status: 403 });
    }

    const now = Date.now();
    const active = this.activeSignalSockets(now);
    if (active.length >= MAX_SIGNAL_SOCKETS) {
      return new Response("Signaling room busy", { status: 409 });
    }

    const headerKey = request.headers.get("X-Signal-Public-Key")?.trim();
    const headerPortRaw = request.headers.get("X-Signal-Port")?.trim();
    let initialPublicKey: string | null = null;
    let initialPeer: Peer | null = null;
    let registeredImmediately = false;

    if (headerKey !== undefined && headerKey !== "") {
      if (!validPublicKey(headerKey)) {
        return new Response("Invalid publicKey", { status: 400 });
      }
      initialPublicKey = headerKey;
      if (headerPortRaw !== undefined && headerPortRaw !== "") {
        const parsedPort = Number(headerPortRaw);
        if (!validPort(parsedPort)) {
          return new Response("Invalid port", { status: 400 });
        }
        const result = await this.register({
          publicKey: headerKey,
          ip,
          port: parsedPort,
        });
        if (result.status === "full") {
          return new Response("Token pair is full", { status: 409 });
        }
        initialPeer = result.peer;
        registeredImmediately = true;
      } else {
        initialPeer = await this.getPeer(headerKey);
      }
    }

    const { 0: client, 1: server } = new WebSocketPair();
    this.ctx.acceptWebSocket(server);
    const meta: SignalSocketAttachment = {
      ip,
      publicKey: initialPublicKey,
      connectedAt: now,
    };
    this.socketMeta.set(server, meta);
    server.serializeAttachment(meta);

    const peers = await this.load(now);
    await this.cleanup.require(this.nextAlarmDeadline(peers, now));

    if (initialPeer !== null) {
      this.sendJson(server, { type: "peer", peer: publicPeer(initialPeer) });
    } else if (registeredImmediately) {
      this.sendJson(server, { type: "registered", waiting: true });
    } else if (initialPublicKey !== null) {
      this.sendJson(server, { type: "watching", waiting: true });
    }

    return new Response(null, { status: 101, webSocket: client });
  }

  async webSocketMessage(
    sender: WebSocket,
    message: ArrayBuffer | string,
  ): Promise<void> {
    if (typeof message !== "string") {
      sender.close(1003, "expected text signaling message");
      return;
    }
    if (textEncoder.encode(message).byteLength > MAX_SIGNAL_WS_MESSAGE_BYTES) {
      sender.close(1009, "message too large");
      return;
    }

    let parsed: unknown;
    try {
      parsed = JSON.parse(message);
    } catch {
      this.sendJson(sender, { type: "error", code: 400, error: "invalid JSON" });
      return;
    }
    if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
      this.sendJson(sender, {
        type: "error",
        code: 400,
        error: "expected JSON object",
      });
      return;
    }
    const payload = parsed as Record<string, unknown>;
    const now = Date.now();
    const meta = this.attachment(sender, now);
    if (now - meta.connectedAt >= PEER_TTL_MS) {
      this.socketMeta.delete(sender);
      sender.close(1008, "connection expired");
      return;
    }

    if (payload.type === "register") {
      if (!validPublicKey(payload.publicKey)) {
        this.sendJson(sender, {
          type: "error",
          code: 400,
          error: "invalid publicKey",
        });
        return;
      }
      if (!validPort(payload.port)) {
        this.sendJson(sender, { type: "error", code: 400, error: "invalid port" });
        return;
      }
      if (
        payload.directEndpoints !== undefined &&
        !validDirectEndpoints(payload.directEndpoints)
      ) {
        this.sendJson(sender, {
          type: "error",
          code: 400,
          error: "invalid directEndpoints",
        });
        return;
      }
      if (
        payload.directEndpointsSignature !== undefined &&
        !validEndpointSignature(payload.directEndpointsSignature)
      ) {
        this.sendJson(sender, {
          type: "error",
          code: 400,
          error: "invalid directEndpointsSignature",
        });
        return;
      }
      if (
        payload.relayHint !== undefined &&
        !validRelayHint(payload.relayHint)
      ) {
        this.sendJson(sender, {
          type: "error",
          code: 400,
          error: "invalid relayHint",
        });
        return;
      }

      if (meta.publicKey !== payload.publicKey) {
        meta.publicKey = payload.publicKey;
        sender.serializeAttachment(meta);
      }

      const result = await this.register({
        publicKey: payload.publicKey,
        ip: meta.ip,
        port: payload.port,
        directEndpoints: payload.directEndpoints,
        directEndpointsSignature: payload.directEndpointsSignature,
        relayHint: payload.relayHint,
      });
      if (result.status === "full") {
        this.sendJson(sender, {
          type: "error",
          code: 409,
          error: "token pair is full",
        });
        sender.close(1008, "token pair is full");
        return;
      }
      if (result.peer !== null) {
        this.sendJson(sender, { type: "peer", peer: publicPeer(result.peer) });
      } else {
        this.sendJson(sender, { type: "registered", waiting: true });
      }
      return;
    }

    if (payload.type === "watch") {
      if (!validPublicKey(payload.publicKey)) {
        this.sendJson(sender, {
          type: "error",
          code: 400,
          error: "invalid publicKey",
        });
        return;
      }
      if (meta.publicKey !== payload.publicKey) {
        meta.publicKey = payload.publicKey;
        sender.serializeAttachment(meta);
      }
      const peer = await this.getPeer(payload.publicKey);
      if (peer !== null) {
        this.sendJson(sender, { type: "peer", peer: publicPeer(peer) });
      } else {
        this.sendJson(sender, { type: "watching", waiting: true });
      }
      return;
    }

    this.sendJson(sender, {
      type: "error",
      code: 400,
      error: "unsupported signaling message type",
    });
  }

  async webSocketClose(sender: WebSocket): Promise<void> {
    this.socketMeta.delete(sender);
  }

  async webSocketError(sender: WebSocket): Promise<void> {
    this.socketMeta.delete(sender);
  }

  /** Storage TTL alarm: drop everything once the pair has gone stale. */
  async alarm(): Promise<void> {
    const now = Date.now();
    // Refresh from storage in alarm() so eviction is always authoritative.
    this.peersCache = null;
    const peers = await this.load(now);
    const activeSockets = this.activeSignalSockets(now);
    const hasPeers = Object.keys(peers).length > 0;

    if (!hasPeers && activeSockets.length === 0) {
      await this.ctx.storage.deleteAll();
      this.peersCache = {};
      await this.cleanup.replace(null);
      return;
    }
    if (!hasPeers) {
      await this.ctx.storage.delete(STORAGE_KEY);
      this.peersCache = {};
    }
    await this.cleanup.replace(this.nextAlarmDeadline(peers, now, activeSockets));
  }

  /** Load peers from in-memory cache (hydrating once), evicting expired entries. */
  private async load(now: number): Promise<PeerMap> {
    if (this.peersCache === null) {
      this.peersCache =
        (await this.ctx.storage.get<PeerMap>(STORAGE_KEY)) ?? {};
    }
    let changed = false;
    for (const [key, peer] of Object.entries(this.peersCache)) {
      if (now - peer.updatedAt > PEER_TTL_MS) {
        delete this.peersCache[key];
        changed = true;
      }
    }
    if (changed) {
      await this.save(this.peersCache);
    }
    return this.peersCache;
  }

  private async save(peers: PeerMap): Promise<void> {
    await this.ctx.storage.put(STORAGE_KEY, peers);
    this.peersCache = peers;
  }

  private awaitPeer(publicKey: string, waitMs: number): Promise<Peer | null> {
    if (this.waiters.size >= MAX_WAITERS) {
      const oldest = this.waiters.values().next().value;
      if (oldest) {
        clearTimeout(oldest.timer);
        this.waiters.delete(oldest);
        oldest.resolve(null);
      }
    }
    return new Promise<Peer | null>((resolve) => {
      const waiter: PeerWaiter = {
        publicKey,
        resolve,
        timer: setTimeout(() => {
          this.waiters.delete(waiter);
          resolve(null);
        }, waitMs),
      };
      this.waiters.add(waiter);
    });
  }

  private notifyPeerArrived(peer: Peer): void {
    for (const waiter of Array.from(this.waiters)) {
      if (waiter.publicKey === peer.publicKey) continue;
      clearTimeout(waiter.timer);
      this.waiters.delete(waiter);
      waiter.resolve(peer);
    }

    const sockets = this.ctx.getWebSockets();
    if (sockets.length === 0) return;
    const message = JSON.stringify({ type: "peer", peer: publicPeer(peer) });
    const now = Date.now();
    for (const socket of sockets) {
      const meta = this.attachment(socket, now);
      if (meta.publicKey === null || meta.publicKey === peer.publicKey) {
        continue;
      }
      try {
        socket.send(message);
      } catch {
        this.socketMeta.delete(socket);
        try {
          socket.close(1011, "signaling push failed");
        } catch {
          // Already closed.
        }
      }
    }
  }

  private attachment(socket: WebSocket, now: number): SignalSocketAttachment {
    const cached = this.socketMeta.get(socket);
    if (cached !== undefined) return cached;
    const stored =
      socket.deserializeAttachment() as Partial<SignalSocketAttachment> | null;
    const hydrated: SignalSocketAttachment = {
      ip: stored?.ip ?? "",
      publicKey: stored?.publicKey ?? null,
      connectedAt: stored?.connectedAt ?? now,
    };
    this.socketMeta.set(socket, hydrated);
    return hydrated;
  }

  private activeSignalSockets(now: number): WebSocket[] {
    return this.ctx.getWebSockets().filter((socket) => {
      const meta = this.attachment(socket, now);
      if (now - meta.connectedAt < PEER_TTL_MS) return true;
      this.socketMeta.delete(socket);
      try {
        socket.close(1008, "connection expired");
      } catch {
        // Already closed.
      }
      return false;
    });
  }

  private nextAlarmDeadline(
    peers: PeerMap,
    now: number,
    sockets: WebSocket[] = this.ctx.getWebSockets(),
  ): number | null {
    const peerDeadline = cleanupDeadline(peers);
    const socketDeadlines = sockets.map(
      (socket) => this.attachment(socket, now).connectedAt + PEER_TTL_MS,
    );
    const candidates: number[] = [];
    if (peerDeadline !== null) candidates.push(peerDeadline);
    if (socketDeadlines.length > 0) {
      candidates.push(Math.min(...socketDeadlines));
    }
    return candidates.length === 0 ? null : Math.min(...candidates);
  }

  private sendJson(socket: WebSocket, body: Record<string, unknown>): void {
    try {
      socket.send(JSON.stringify(body));
    } catch {
      this.socketMeta.delete(socket);
    }
  }
}
