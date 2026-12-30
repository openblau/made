import { env } from "cloudflare:workers";
import { afterEach, describe, expect, it, vi } from "vitest";
import { reset, runInDurableObject } from "cloudflare:test";
import worker, { RendezvousRoom, locationHintForRequest } from "../src/index";
import { PEER_TTL_MS, SignalingRoom } from "../src/signaling";

const endpoint = "https://rendezvous.example.test";

function token(): string {
  return `ABCDEFGH${crypto.randomUUID().replaceAll("-", "")}`;
}

function publicKey(seed: number): string {
  return btoa(
    String.fromCharCode(...Array.from({ length: 32 }, (_, index) => seed + index)),
  );
}

function request(
  path: string,
  body?: unknown,
  init: RequestInit = {},
): Request {
  const headers = new Headers(init.headers);
  if (!headers.has("CF-Connecting-IP")) {
    headers.set("CF-Connecting-IP", "203.0.113.10");
  }
  if (body !== undefined && !headers.has("content-type")) {
    headers.set("content-type", "application/json");
  }
  return new Request(`${endpoint}${path}`, {
    ...init,
    method: body === undefined ? "GET" : "POST",
    headers,
    body: body === undefined ? undefined : JSON.stringify(body),
  });
}

async function fetch(request: Request): Promise<Response> {
  return worker.fetch(request, env);
}

function nextJsonMessage(socket: WebSocket): Promise<Record<string, unknown>> {
  return new Promise((resolve) => {
    const handler = (event: MessageEvent) => {
      if (typeof event.data !== "string") return;
      socket.removeEventListener("message", handler);
      resolve(JSON.parse(event.data) as Record<string, unknown>);
    };
    socket.addEventListener("message", handler);
  });
}

afterEach(async () => {
  vi.restoreAllMocks();
  await reset();
});

describe("signaling", () => {
  it("introduces two peers immediately and rejects a third", async () => {
    const pairingToken = token();
    const first = { token: pairingToken, publicKey: publicKey(1), port: 40_001 };
    const second = { token: pairingToken, publicKey: publicKey(2), port: 40_002 };
    const third = { token: pairingToken, publicKey: publicKey(3), port: 40_003 };

    const firstResponse = await fetch(request("/register", first));
    expect(firstResponse.status).toBe(204);

    const secondResponse = await fetch(
      request("/register", second, {
        headers: { "CF-Connecting-IP": "203.0.113.11" },
      }),
    );
    expect(secondResponse.status).toBe(200);
    await expect(secondResponse.json()).resolves.toEqual({
      publicKey: first.publicKey,
      ip: "203.0.113.10",
      port: first.port,
    });

    const refreshResponse = await fetch(request("/register", first));
    expect(refreshResponse.status).toBe(200);
    await expect(refreshResponse.json()).resolves.toEqual({
      publicKey: second.publicKey,
      ip: "203.0.113.11",
      port: second.port,
    });

    expect((await fetch(request("/register", third))).status).toBe(409);
  });

  it("looks up peers with a POST body and keeps secrets out of the URL", async () => {
    const pairingToken = token();
    const firstKey = publicKey(10);
    const secondKey = publicKey(20);
    await fetch(
      request("/register", {
        token: pairingToken,
        publicKey: firstKey,
        port: 41_001,
      }),
    );
    await fetch(
      request("/register", {
        token: pairingToken,
        publicKey: secondKey,
        port: 41_002,
      }),
    );

    const lookupRequest = request("/get-peer", {
      token: pairingToken,
      publicKey: firstKey,
    });
    expect(lookupRequest.url).not.toContain(pairingToken);
    expect(lookupRequest.url).not.toContain(firstKey);
    const response = await fetch(lookupRequest);
    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      publicKey: secondKey,
      port: 41_002,
    });

    const legacy = await fetch(
      request(`/get-peer?token=${pairingToken}&publicKey=${firstKey}`),
    );
    expect(legacy.status).toBe(405);
  });

  it("caches PeerMap in DO memory so repeated getPeer calls avoid redundant storage reads", async () => {
    const pairingToken = token();
    const stub = env.SIGNALS.get(env.SIGNALS.idFromName(pairingToken));
    const firstKey = publicKey(31);
    const secondKey = publicKey(32);
    await stub.register({ publicKey: firstKey, ip: "203.0.113.1", port: 44_101 });
    await stub.register({ publicKey: secondKey, ip: "203.0.113.2", port: 44_102 });

    await runInDurableObject(stub, async (instance, state) => {
      const getSpy = vi.spyOn(state.storage, "get");
      for (let index = 0; index < 20; index += 1) {
        const peer = await (instance as SignalingRoom).getPeer(firstKey);
        expect(peer?.publicKey).toBe(secondKey);
      }
      expect(getSpy).toHaveBeenCalledTimes(0);

      // Reconstructed DO hydrates once from storage, then serves from memory.
      const reconstructed = new SignalingRoom(state, env);
      for (let index = 0; index < 10; index += 1) {
        const peer = await reconstructed.getPeer(firstKey);
        expect(peer?.publicKey).toBe(secondKey);
      }
      expect(getSpy).toHaveBeenCalledTimes(1);
    });
  });

  it("exchanges optional signed directEndpoints and relayHint metadata", async () => {
    const pairingToken = token();
    const firstKey = publicKey(41);
    const secondKey = publicKey(42);
    const directEndpoints = ["100.64.10.2:41001", "[fd7a:115c:a1e0::1]:41001"];
    const directEndpointsSignature = "c2lnbmF0dXJlLWJ5dGVz";
    const relayHint = "wnam";

    const firstRes = await fetch(
      request("/register", {
        token: pairingToken,
        publicKey: firstKey,
        port: 41_001,
        directEndpoints,
        directEndpointsSignature,
        relayHint,
      }),
    );
    expect(firstRes.status).toBe(204);

    const secondRes = await fetch(
      request("/register", {
        token: pairingToken,
        publicKey: secondKey,
        port: 41_002,
      }),
    );
    expect(secondRes.status).toBe(200);
    await expect(secondRes.json()).resolves.toEqual({
      publicKey: firstKey,
      ip: "203.0.113.10",
      port: 41_001,
      directEndpoints,
      directEndpointsSignature,
      relayHint,
    });

    // Rejects invalid directEndpoints / relayHint / waitMs.
    expect(
      (
        await fetch(
          request("/register", {
            token: pairingToken,
            publicKey: firstKey,
            port: 41_001,
            directEndpoints: Array.from({ length: 9 }, (_, i) => `10.0.0.${i}:4000`),
          }),
        )
      ).status,
    ).toBe(400);
    expect(
      (
        await fetch(
          request("/register", {
            token: pairingToken,
            publicKey: firstKey,
            port: 41_001,
            waitMs: 60_000,
          }),
        )
      ).status,
    ).toBe(400);
  });

  it("delivers peer endpoints instantaneously over WebSocket push without polling", async () => {
    const pairingToken = token();
    const firstKey = publicKey(51);
    const secondKey = publicKey(52);

    // Rejects token in URL query string.
    const badQuery = await fetch(
      request(`/signal/ws?token=${pairingToken}`, undefined, {
        headers: {
          Upgrade: "websocket",
          Authorization: `Bearer ${pairingToken}`,
        },
      }),
    );
    expect(badQuery.status).toBe(400);

    // Rejects missing auth header.
    const missingAuth = await fetch(
      request("/signal/ws", undefined, { headers: { Upgrade: "websocket" } }),
    );
    expect(missingAuth.status).toBe(401);

    // Peer 1 connects and registers over WS push (1-RTT upgrade header path).
    const firstWsRes = await fetch(
      request("/signal/ws", undefined, {
        headers: {
          Upgrade: "websocket",
          Authorization: `Bearer ${pairingToken}`,
          "CF-Connecting-IP": "203.0.113.51",
          "X-Signal-Public-Key": firstKey,
          "X-Signal-Port": "45001",
        },
      }),
    );
    expect(firstWsRes.status).toBe(101);
    const firstWs = firstWsRes.webSocket;
    expect(firstWs).toBeDefined();
    firstWs?.accept();

    const firstStatus = await nextJsonMessage(firstWs!);
    expect(firstStatus).toEqual({ type: "registered", waiting: true });

    const pushedPeerPromise = nextJsonMessage(firstWs!);

    // Peer 2 registers via HTTP POST /register with directEndpoints; Peer 1
    // receives push notification immediately while Peer 2 gets Peer 1 in its response.
    const secondRes = await fetch(
      request(
        "/register",
        {
          token: pairingToken,
          publicKey: secondKey,
          port: 45_002,
          directEndpoints: ["100.64.0.2:45002"],
          relayHint: "enam",
        },
        { headers: { "CF-Connecting-IP": "203.0.113.52" } },
      ),
    );
    expect(secondRes.status).toBe(200);
    await expect(secondRes.json()).resolves.toEqual({
      publicKey: firstKey,
      ip: "203.0.113.51",
      port: 45_001,
    });

    await expect(pushedPeerPromise).resolves.toEqual({
      type: "peer",
      peer: {
        publicKey: secondKey,
        ip: "203.0.113.52",
        port: 45_002,
        directEndpoints: ["100.64.0.2:45002"],
        relayHint: "enam",
      },
    });

    firstWs?.close(1000, "done");
  });

  it("supports WebSocket message-driven register/watch push between two WS peers", async () => {
    const pairingToken = token();
    const firstKey = publicKey(61);
    const secondKey = publicKey(62);

    const openSignalWs = async (ip: string) => {
      const res = await fetch(
        request("/signal/ws", undefined, {
          headers: {
            Upgrade: "websocket",
            "X-Signal-Token": pairingToken,
            "CF-Connecting-IP": ip,
          },
        }),
      );
      expect(res.status).toBe(101);
      const ws = res.webSocket!;
      ws.accept();
      return ws;
    };

    const wsA = await openSignalWs("203.0.113.61");
    const ackA = nextJsonMessage(wsA);
    wsA.send(JSON.stringify({ type: "register", publicKey: firstKey, port: 46_001 }));
    await expect(ackA).resolves.toEqual({ type: "registered", waiting: true });

    const pushToA = nextJsonMessage(wsA);
    const wsB = await openSignalWs("203.0.113.62");
    const replyB = nextJsonMessage(wsB);
    wsB.send(
      JSON.stringify({
        type: "register",
        publicKey: secondKey,
        port: 46_002,
        directEndpoints: ["192.168.1.20:46002"],
      }),
    );

    await expect(replyB).resolves.toEqual({
      type: "peer",
      peer: { publicKey: firstKey, ip: "203.0.113.61", port: 46_001 },
    });
    await expect(pushToA).resolves.toEqual({
      type: "peer",
      peer: {
        publicKey: secondKey,
        ip: "203.0.113.62",
        port: 46_002,
        directEndpoints: ["192.168.1.20:46002"],
      },
    });

    wsA.close(1000, "done");
    wsB.close(1000, "done");
  });

  it("supports HTTP long-poll waitMs on POST /register and POST /get-peer", async () => {
    const pairingToken = token();
    const firstKey = publicKey(71);
    const secondKey = publicKey(72);

    const waitingRegister = fetch(
      request(
        "/register",
        {
          token: pairingToken,
          publicKey: firstKey,
          port: 47_001,
          waitMs: 5_000,
        },
        { headers: { "CF-Connecting-IP": "203.0.113.71" } },
      ),
    );

    await new Promise((resolve) => setTimeout(resolve, 20));
    const secondRegister = await fetch(
      request(
        "/register",
        {
          token: pairingToken,
          publicKey: secondKey,
          port: 47_002,
        },
        { headers: { "CF-Connecting-IP": "203.0.113.72" } },
      ),
    );
    expect(secondRegister.status).toBe(200);
    await expect(secondRegister.json()).resolves.toMatchObject({
      publicKey: firstKey,
      ip: "203.0.113.71",
      port: 47_001,
    });

    const firstResult = await waitingRegister;
    expect(firstResult.status).toBe(200);
    await expect(firstResult.json()).resolves.toMatchObject({
      publicKey: secondKey,
      ip: "203.0.113.72",
      port: 47_002,
    });

    // POST /get-peer with waitMs on an empty second token times out cleanly with 204.
    const emptyWait = await fetch(
      request("/get-peer", {
        token: token(),
        publicKey: firstKey,
        waitMs: 30,
      }),
    );
    expect(emptyWait.status).toBe(204);
  });

  it("rejects malformed and oversized signaling requests", async () => {
    const valid = { token: token(), publicKey: publicKey(1), port: 42_001 };
    expect((await fetch(request("/register", { ...valid, token: "repeated".repeat(5) }))).status).toBe(400);
    expect((await fetch(request("/register", { ...valid, publicKey: "not-a-key" }))).status).toBe(400);
    expect((await fetch(request("/register", { ...valid, port: 0 }))).status).toBe(400);

    const oversized = new Request(`${endpoint}/register`, {
      method: "POST",
      headers: {
        "CF-Connecting-IP": "203.0.113.10",
        "content-length": "5000",
      },
      body: "{}",
    });
    expect((await fetch(oversized)).status).toBe(413);
  });

  it("rejects an oversized streamed body without buffering it", async () => {
    let pulled = 0;
    let cancelled = false;
    const chunk = new Uint8Array(1024).fill(0x20);
    const body = new ReadableStream<Uint8Array>({
      pull(controller) {
        pulled += chunk.byteLength;
        controller.enqueue(chunk);
      },
      cancel() {
        cancelled = true;
      },
    });
    const response = await fetch(
      new Request(`${endpoint}/register`, {
        method: "POST",
        headers: {
          "CF-Connecting-IP": "203.0.113.10",
          "content-type": "application/json",
        },
        body,
      }),
    );
    expect(response.status).toBe(413);
    expect(cancelled).toBe(true);
    expect(pulled).toBeLessThanOrEqual(16 * 1024);
  });

  it("requires the trusted Cloudflare source header in production", async () => {
    const response = await fetch(
      new Request(`${endpoint}/register`, {
        method: "POST",
        body: JSON.stringify({
          token: token(),
          publicKey: publicKey(1),
          port: 43_001,
        }),
      }),
    );
    expect(response.status).toBe(403);
  });

  it("evicts expired registrations from both in-memory cache and cold storage", async () => {
    const pairingToken = token();
    const stub = env.SIGNALS.get(env.SIGNALS.idFromName(pairingToken));
    const firstKey = publicKey(1);
    const secondKey = publicKey(2);
    await stub.register({ publicKey: firstKey, ip: "203.0.113.1", port: 44_001 });
    await stub.register({ publicKey: secondKey, ip: "203.0.113.2", port: 44_002 });

    // Hot cache TTL eviction when time advances past PEER_TTL_MS.
    await runInDurableObject(stub, async (instance, state) => {
      const future = Date.now() + PEER_TTL_MS + 10;
      const clock = vi.spyOn(Date, "now").mockReturnValue(future);
      await expect((instance as SignalingRoom).getPeer(firstKey)).resolves.toBeNull();
      clock.mockRestore();

      // Cold storage hydration TTL eviction after DO restart.
      await state.storage.put("peers", {
        [secondKey]: {
          publicKey: secondKey,
          ip: "203.0.113.2",
          port: 44_002,
          updatedAt: 0,
        },
      });
      const reconstructed = new SignalingRoom(state, env);
      await expect(reconstructed.getPeer(firstKey)).resolves.toBeNull();
    });
  });
});

describe("WebSocket relay", () => {
  function upgradeRequest(
    pairingToken: string,
    extraHeaders: Record<string, string> = {},
  ): Request {
    return request(`/room/${pairingToken}`, undefined, {
      headers: {
        "CF-Connecting-IP": `203.0.113.${Math.floor(Math.random() * 200) + 1}`,
        Upgrade: "websocket",
        ...extraHeaders,
      },
    });
  }

  it("bounds each room to two peers", async () => {
    const pairingToken = token();
    const first = await fetch(upgradeRequest(pairingToken));
    const second = await fetch(upgradeRequest(pairingToken));
    expect(first.status).toBe(101);
    expect(second.status).toBe(101);
    first.webSocket?.accept();
    second.webSocket?.accept();

    expect((await fetch(upgradeRequest(pairingToken))).status).toBe(409);
    first.webSocket?.close();
    second.webSocket?.close();
  });

  it("rejects low-entropy room identifiers", async () => {
    expect((await fetch(upgradeRequest("a".repeat(40)))).status).toBe(400);
    expect((await fetch(upgradeRequest("too-short"))).status).toBe(400);
  });

  it("validates optional room capability tokens and exchanges endpoint hints", async () => {
    const pairingToken = token();
    const capability = token();
    const wrongCapability = token();

    // Rejects malformed / low-entropy capability header at edge.
    expect(
      (
        await fetch(
          upgradeRequest(pairingToken, { Authorization: "Bearer too-short" }),
        )
      ).status,
    ).toBe(401);
    expect(
      (
        await fetch(
          upgradeRequest(pairingToken, { Authorization: `Bearer ${"a".repeat(40)}` }),
        )
      ).status,
    ).toBe(401);

    // Peer 1 connects with capability + endpoint hint.
    const first = await fetch(
      upgradeRequest(pairingToken, {
        Authorization: `Bearer ${capability}`,
        "X-Endpoint-Hint": "100.64.1.1:41001",
      }),
    );
    expect(first.status).toBe(101);
    first.webSocket?.accept();

    // Peer 2 without capability or with wrong capability is rejected (401).
    expect((await fetch(upgradeRequest(pairingToken))).status).toBe(401);
    expect(
      (
        await fetch(
          upgradeRequest(pairingToken, {
            Authorization: `Bearer ${wrongCapability}`,
          }),
        )
      ).status,
    ).toBe(401);

    // Peer 2 with matching capability succeeds and both exchange endpoint hints.
    const firstJoined = nextJsonMessage(first.webSocket!);
    const second = await fetch(
      upgradeRequest(pairingToken, {
        Authorization: `Bearer ${capability}`,
        "X-Endpoint-Hint": "100.64.1.2:41002",
      }),
    );
    expect(second.status).toBe(101);
    second.webSocket?.accept();
    const secondJoined = nextJsonMessage(second.webSocket!);

    await expect(firstJoined).resolves.toEqual({
      type: "peer-joined",
      endpointHint: "100.64.1.2:41002",
    });
    await expect(secondJoined).resolves.toEqual({
      type: "peer-joined",
      endpointHint: "100.64.1.1:41001",
    });

    // Verify raw capability is never persisted in DO attachment (only SHA-256 hash).
    const stub = env.ROOMS.get(env.ROOMS.idFromName(pairingToken));
    await runInDurableObject(stub, async (_instance, state) => {
      for (const socket of state.getWebSockets()) {
        const attachment = socket.deserializeAttachment() as {
          capabilityHash?: string;
        };
        expect(attachment.capabilityHash).toMatch(/^[0-9a-f]{64}$/);
        expect(attachment.capabilityHash).not.toBe(capability);
      }
    });

    first.webSocket?.close();
    second.webSocket?.close();
  });

  it("closes a sender that exceeds the 1 MiB message-size limit", async () => {
    const pairingToken = token();
    const response = await fetch(upgradeRequest(pairingToken));
    const socket = response.webSocket;
    expect(response.status).toBe(101);
    expect(socket).toBeDefined();
    socket?.accept();

    const closed = new Promise<CloseEvent>((resolve) =>
      socket?.addEventListener("close", resolve),
    );
    // Invoke directly in DO so we verify RendezvousRoom's 1 MiB cap regardless
    // of workerd's transport frame cap.
    const stub = env.ROOMS.get(env.ROOMS.idFromName(pairingToken));
    await runInDurableObject(stub, async (instance, state) => {
      const [server] = state.getWebSockets();
      await (instance as RendezvousRoom).webSocketMessage(
        server,
        new ArrayBuffer(1024 * 1024 + 1),
      );
    });
    await expect(closed).resolves.toMatchObject({ code: 1009 });
  });

  it("sustains >= 250 msgs/s and >= 10 Mbps binary bursts with zero per-frame serializeAttachment", async () => {
    const pairingToken = token();
    const first = await fetch(upgradeRequest(pairingToken));
    const second = await fetch(upgradeRequest(pairingToken));
    expect(first.status).toBe(101);
    expect(second.status).toBe(101);
    if (second.webSocket) second.webSocket.binaryType = "arraybuffer";
    first.webSocket?.accept();
    second.webSocket?.accept();

    const stub = env.ROOMS.get(env.ROOMS.idFromName(pairingToken));
    const liveFrames = 80;
    const liveFrameBytes = 16 * 1024; // 80 * 16 KiB = 1.28 MiB (> old 60 msg / 1 MiB ceilings)
    let receivedFrames = 0;
    let receivedBytes = 0;
    const done = new Promise<void>((resolve) => {
      second.webSocket?.addEventListener("message", (event) => {
        const data = event.data as unknown;
        if (typeof data === "string") return;
        const size =
          data instanceof Blob
            ? data.size
            : data && typeof (data as { byteLength?: unknown }).byteLength === "number"
              ? (data as { byteLength: number }).byteLength
              : 0;
        receivedFrames += 1;
        receivedBytes += size;
        if (receivedFrames === liveFrames) resolve();
      });
    });

    let serializeCalls = 0;
    let deserializeCalls = 0;
    let alarmWrites = 0;
    await runInDurableObject(stub, async (_instance, state) => {
      for (const socket of state.getWebSockets()) {
        const origSerialize = socket.serializeAttachment.bind(socket);
        socket.serializeAttachment = ((attachment: unknown) => {
          serializeCalls += 1;
          return origSerialize(attachment);
        }) as typeof socket.serializeAttachment;

        const origDeserialize = socket.deserializeAttachment.bind(socket);
        socket.deserializeAttachment = (() => {
          deserializeCalls += 1;
          return origDeserialize();
        }) as typeof socket.deserializeAttachment;
      }
      const origSetAlarm = state.storage.setAlarm.bind(state.storage);
      state.storage.setAlarm = ((scheduledTime, options) => {
        alarmWrites += 1;
        return origSetAlarm(scheduledTime, options);
      }) as typeof state.storage.setAlarm;
    });

    const payload = new Uint8Array(liveFrameBytes);
    for (let index = 0; index < liveFrames; index += 1) {
      first.webSocket?.send(payload);
    }
    await done;

    expect(receivedFrames).toBe(liveFrames);
    expect(receivedBytes).toBe(liveFrames * liveFrameBytes);
    expect(serializeCalls).toBe(0);
    expect(deserializeCalls).toBe(0);
    expect(alarmWrites).toBe(0);

    // Verify deterministic sustained burst directly in DO: 300 x 16 KiB = 4.8 MiB
    // (~38.4 Mbps) in a simulated 1-second window (300 msgs/s) without tripping limits
    // or calling serializeAttachment / deserializeAttachment / setAlarm.
    let closedEarly = false;
    first.webSocket?.addEventListener("close", () => {
      closedEarly = true;
    });
    await runInDurableObject(stub, async (instance, state) => {
      const [sender] = state.getWebSockets();
      const baseTime = Date.now() + 10_000; // Fresh 10s accounting window
      const clock = vi.spyOn(Date, "now");
      const burstFrame = new ArrayBuffer(16 * 1024);
      for (let index = 0; index < 300; index += 1) {
        clock.mockReturnValue(baseTime + index * 3); // 300 msgs in 900ms (~333 msgs/s, ~42 Mbps)
        await (instance as RendezvousRoom).webSocketMessage(sender, burstFrame);
      }
      clock.mockRestore();
    });
    expect(closedEarly).toBe(false);
    expect(serializeCalls).toBe(0);
    expect(deserializeCalls).toBe(0);
    expect(alarmWrites).toBe(0);

    first.webSocket?.close();
    second.webSocket?.close();
  });

  it("separates opaque binary payloads from reserved text control frames", async () => {
    const pairingToken = token();
    const first = await fetch(upgradeRequest(pairingToken));
    const second = await fetch(upgradeRequest(pairingToken));
    expect(first.status).toBe(101);
    expect(second.status).toBe(101);
    if (second.webSocket) second.webSocket.binaryType = "arraybuffer";
    first.webSocket?.accept();
    second.webSocket?.accept();

    // Binary payload whose raw bytes spell {"type":"peer-left"} must relay untouched.
    const binarySpoof = new TextEncoder().encode(JSON.stringify({ type: "peer-left" }));
    const receivedBinary = new Promise<Uint8Array>((resolve) => {
      second.webSocket?.addEventListener("message", (event) => {
        const data = event.data as unknown;
        if (typeof data === "string") return;
        if (data instanceof Blob) {
          void data.arrayBuffer().then((buf) => resolve(new Uint8Array(buf)));
        } else if (data instanceof ArrayBuffer) {
          resolve(new Uint8Array(data));
        } else if (ArrayBuffer.isView(data)) {
          resolve(new Uint8Array(data.buffer, data.byteOffset, data.byteLength));
        } else if (data && typeof (data as { byteLength?: unknown }).byteLength === "number") {
          resolve(new Uint8Array(data as ArrayBuffer));
        }
      });
    });
    first.webSocket?.send(binarySpoof);
    await expect(receivedBinary).resolves.toEqual(binarySpoof);

    // Non-control legacy text frame still relays cleanly.
    const receivedText = new Promise<string>((resolve) => {
      second.webSocket?.addEventListener("message", (event) => {
        if (event.data === "hello") resolve(event.data);
      });
    });
    first.webSocket?.send("hello");
    await expect(receivedText).resolves.toBe("hello");

    // Text frame spoofing a reserved relay control event is rejected with 1003.
    const closed = new Promise<CloseEvent>((resolve) =>
      first.webSocket?.addEventListener("close", resolve),
    );
    first.webSocket?.send(JSON.stringify({ type: "peer-left" }));
    await expect(closed).resolves.toMatchObject({ code: 1003 });

    second.webSocket?.close();
  });

  it("handles single-peer backpressure with control hints and isolates slow receivers", async () => {
    const pairingToken = token();
    const first = await fetch(
      upgradeRequest(pairingToken, { "X-Endpoint-Hint": "peer-a:40001" }),
    );
    const firstJoined = nextJsonMessage(first.webSocket!);
    first.webSocket?.accept();

    const second = await fetch(
      upgradeRequest(pairingToken, { "X-Endpoint-Hint": "peer-b:40002" }),
    );
    if (second.webSocket) second.webSocket.binaryType = "arraybuffer";
    const secondJoined = nextJsonMessage(second.webSocket!);
    second.webSocket?.accept();

    // Consume initial peer-joined notifications.
    await expect(firstJoined).resolves.toEqual({
      type: "peer-joined",
      endpointHint: "peer-b:40002",
    });
    await expect(secondJoined).resolves.toEqual({
      type: "peer-joined",
      endpointHint: "peer-a:40001",
    });

    const stub = env.ROOMS.get(env.ROOMS.idFromName(pairingToken));
    const findSockets = (state: DurableObjectState) => {
      const sockets = state.getWebSockets();
      const serverA = sockets.find(
        (s) =>
          (s.deserializeAttachment() as { endpointHint?: string } | null)
            ?.endpointHint === "peer-a:40001",
      );
      const serverB = sockets.find(
        (s) =>
          (s.deserializeAttachment() as { endpointHint?: string } | null)
            ?.endpointHint === "peer-b:40002",
      );
      if (!serverA || !serverB) throw new Error("missing room sockets");
      return { serverA, serverB };
    };

    // Soft backpressure (> 2 MiB, <= 4 MiB): warns sender and still relays frame.
    const warnNotice = nextJsonMessage(first.webSocket!);
    const deliveredSoft = new Promise<number>((resolve) => {
      second.webSocket?.addEventListener("message", (event) => {
        const data = event.data as unknown;
        if (typeof data === "string") return;
        if (data instanceof Blob) {
          resolve(data.size);
        } else if (data && typeof (data as { byteLength?: unknown }).byteLength === "number") {
          resolve((data as { byteLength: number }).byteLength);
        }
      });
    });
    await runInDurableObject(stub, async (instance, state) => {
      const { serverA, serverB } = findSockets(state);
      Object.defineProperty(serverB, "bufferedAmount", {
        value: 2 * 1024 * 1024 + 1024,
        configurable: true,
      });
      await (instance as RendezvousRoom).webSocketMessage(
        serverA,
        new ArrayBuffer(4096),
      );
    });
    await expect(warnNotice).resolves.toMatchObject({
      type: "backpressure",
      action: "slow-down",
      limitBytes: 4 * 1024 * 1024,
    });
    await expect(deliveredSoft).resolves.toBe(4096);

    // Hard backpressure (> 4 MiB): closes ONLY the slow receiver (1013); healthy sender stays open!
    let senderClosed = false;
    first.webSocket?.addEventListener("close", () => {
      senderClosed = true;
    });
    const receiverClosed = new Promise<CloseEvent>((resolve) =>
      second.webSocket?.addEventListener("close", resolve),
    );
    const hardNotice = nextJsonMessage(first.webSocket!);

    await runInDurableObject(stub, async (instance, state) => {
      const { serverA, serverB } = findSockets(state);
      Object.defineProperty(serverB, "bufferedAmount", {
        value: 4 * 1024 * 1024,
        configurable: true,
      });
      await (instance as RendezvousRoom).webSocketMessage(
        serverA,
        new ArrayBuffer(4096),
      );
    });

    await expect(receiverClosed).resolves.toMatchObject({ code: 1013 });
    await expect(hardNotice).resolves.toMatchObject({
      type: "backpressure",
      action: "receiver-closed",
    });
    expect(senderClosed).toBe(false);

    first.webSocket?.close();
  });

  it("closes a sender that exceeds the 2,000 messages / 10s rate limit", async () => {
    const pairingToken = token();
    const response = await fetch(upgradeRequest(pairingToken));
    const socket = response.webSocket;
    expect(socket).toBeDefined();
    socket?.accept();
    const closed = new Promise<CloseEvent>((resolve) =>
      socket?.addEventListener("close", resolve),
    );
    const stub = env.ROOMS.get(env.ROOMS.idFromName(pairingToken));
    await runInDurableObject(stub, async (instance, state) => {
      const [server] = state.getWebSockets();
      const frame = new ArrayBuffer(16);
      for (let index = 0; index < 2_001; index += 1) {
        await (instance as RendezvousRoom).webSocketMessage(server, frame);
      }
    });
    await expect(closed).resolves.toMatchObject({ code: 1008 });
  });

  it("bounds relay throughput at 16 MiB / 10s even below the message-count limit", async () => {
    const pairingToken = token();
    const response = await fetch(upgradeRequest(pairingToken));
    const socket = response.webSocket;
    socket?.accept();
    const closed = new Promise<CloseEvent>((resolve) =>
      socket?.addEventListener("close", resolve),
    );
    const stub = env.ROOMS.get(env.ROOMS.idFromName(pairingToken));
    await runInDurableObject(stub, async (instance, state) => {
      const [server] = state.getWebSockets();
      const chunk = new ArrayBuffer(1024 * 1024);
      for (let index = 0; index < 17; index += 1) {
        await (instance as RendezvousRoom).webSocketMessage(server, chunk);
      }
    });
    await expect(closed).resolves.toMatchObject({ code: 1013 });
  });
});

describe("DO geo-placement locationHint", () => {
  function requestWithCf(cf?: Record<string, unknown>): Request {
    const req = new Request(`${endpoint}/healthz`);
    if (cf !== undefined) {
      Object.defineProperty(req, "cf", { value: cf, configurable: true });
    }
    return req;
  }

  it("maps Cloudflare continents (and NA east/west longitude) to DO locationHint", () => {
    expect(locationHintForRequest(requestWithCf())).toBeUndefined();
    expect(locationHintForRequest(requestWithCf({ continent: "NA", longitude: "-122.4" }))).toEqual({ locationHint: "wnam" });
    expect(locationHintForRequest(requestWithCf({ continent: "NA", longitude: "-74.0" }))).toEqual({ locationHint: "enam" });
    expect(locationHintForRequest(requestWithCf({ continent: "NA" }))).toEqual({ locationHint: "wnam" });
    expect(locationHintForRequest(requestWithCf({ continent: "EU" }))).toEqual({ locationHint: "weur" });
    expect(locationHintForRequest(requestWithCf({ continent: "AS" }))).toEqual({ locationHint: "apac" });
    expect(locationHintForRequest(requestWithCf({ continent: "OC" }))).toEqual({ locationHint: "oc" });
    expect(locationHintForRequest(requestWithCf({ continent: "SA" }))).toEqual({ locationHint: "sam" });
    expect(locationHintForRequest(requestWithCf({ continent: "AF" }))).toEqual({ locationHint: "afr" });
    expect(locationHintForRequest(requestWithCf({ continent: "AN" }))).toBeUndefined();
  });

  it("passes locationHint when resolving ROOMS, SIGNALS, and BUILD_ACTIVITIES stubs", async () => {
    const signalsSpy = vi.spyOn(env.SIGNALS, "get");
    const roomsSpy = vi.spyOn(env.ROOMS, "get");
    const buildSpy = vi.spyOn(env.BUILD_ACTIVITIES, "getByName");

    const sigReq = request("/register", {
      token: token(),
      publicKey: publicKey(91),
      port: 49_001,
    });
    Object.defineProperty(sigReq, "cf", {
      value: { continent: "EU" },
      configurable: true,
    });
    expect((await worker.fetch(sigReq, env)).status).toBe(204);
    expect(signalsSpy).toHaveBeenCalledWith(expect.anything(), {
      locationHint: "weur",
    });

    const roomReq = request(`/room/${token()}`, undefined, {
      headers: { Upgrade: "websocket" },
    });
    Object.defineProperty(roomReq, "cf", {
      value: { continent: "AS" },
      configurable: true,
    });
    const wsRes = await worker.fetch(roomReq, env);
    expect(wsRes.status).toBe(101);
    wsRes.webSocket?.accept();
    wsRes.webSocket?.close();
    expect(roomsSpy).toHaveBeenCalledWith(expect.anything(), {
      locationHint: "apac",
    });

    const buildEnv = {
      ...env,
      APNS_KEY_ID: "LOCKEY",
      APNS_TEAM_ID: "LOCTEAM",
      APNS_PRIVATE_KEY: "dummy",
    };
    const buildReq = new Request(`${endpoint}/live-activities/register`, {
      method: "POST",
      headers: {
        authorization: `Bearer ${"aa".repeat(32)}`,
        "content-type": "application/json",
        "CF-Connecting-IP": "203.0.113.99",
      },
      body: JSON.stringify({
        runKey: "blau/made/42/1",
        token: "bb".repeat(32),
        environment: "sandbox",
      }),
    });
    Object.defineProperty(buildReq, "cf", {
      value: { continent: "NA", longitude: "-73.9" },
      configurable: true,
    });
    expect((await worker.fetch(buildReq, buildEnv)).status).toBe(204);
    expect(buildSpy).toHaveBeenCalledWith(expect.any(String), {
      locationHint: "enam",
    });
  });
});
