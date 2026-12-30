import { env } from "cloudflare:workers";
import { reset, runInDurableObject } from "cloudflare:test";
import { afterEach, describe, expect, it, vi } from "vitest";
import worker from "../src/index";
import {
  BuildActivityRoom,
  cachedProviderToken,
  providerToken,
  pushPayload,
  type BuildState,
} from "../src/build-activity";

interface RuntimeMetric {
  value: number;
  unit: string;
  direction: "lower_is_better" | "higher_is_better";
  suite: string;
  category: string;
  description: string;
  details?: Record<string, number | string | boolean>;
}

function round(value: number): number {
  return Math.round(value * 10_000) / 10_000;
}

function percentile(sorted: number[], fraction: number): number {
  if (sorted.length === 0) return 0;
  const pos = (sorted.length - 1) * fraction;
  const lower = Math.floor(pos);
  const upper = Math.min(lower + 1, sorted.length - 1);
  return sorted[lower] + (sorted[upper] - sorted[lower]) * (pos - lower);
}

async function sampleMs(warmup: number, runs: number, batchSize: number, fn: () => Promise<void>) {
  for (let i = 0; i < warmup; i += 1) await fn();
  const samples: number[] = [];
  for (let i = 0; i < runs; i += 1) {
    // Advance workerd's Spectre-quantized clock across an I/O tick before/after CPU-bound batches.
    await new Promise((resolve) => setTimeout(resolve, 0));
    const start = performance.now();
    for (let j = 0; j < batchSize; j += 1) {
      await fn();
    }
    await new Promise((resolve) => setTimeout(resolve, 0));
    const elapsed = performance.now() - start;
    samples.push(elapsed / batchSize);
  }
  samples.sort((a, b) => a - b);
  const mean = samples.reduce((a, b) => a + b, 0) / samples.length;
  return {
    p50: round(percentile(samples, 0.5)),
    p95: round(percentile(samples, 0.95)),
    p99: round(percentile(samples, 0.99)),
    mean: round(mean),
    min: round(samples[0] ?? 0),
    max: round(samples[samples.length - 1] ?? 0),
    samples: samples.length,
    batch_size: batchSize,
  };
}

function makePublicKey(seed: number): string {
  return btoa(
    String.fromCharCode(...Array.from({ length: 32 }, (_, idx) => (seed + idx) & 0xff)),
  );
}

function makeRequest(path: string, body?: unknown, ip = "203.0.113.10"): Request {
  const headers = new Headers({ "CF-Connecting-IP": ip });
  if (body !== undefined) headers.set("content-type", "application/json");
  return new Request(`https://rendezvous.example.test${path}`, {
    method: body === undefined ? "GET" : "POST",
    headers,
    body: body === undefined ? undefined : JSON.stringify(body),
  });
}

afterEach(async () => {
  vi.restoreAllMocks();
  await reset();
});

describe("rendezvous runtime performance benchmark", () => {
  it("measures HTTP signaling, WebSocket DO relay, and BuildActivity ES256 latency", async () => {
    const metrics: Record<string, RuntimeMetric> = {};

    // 1. /healthz
    const healthz = await sampleMs(5, 7, 50, async () => {
      const res = await worker.fetch(makeRequest("/healthz"), env);
      expect(res.status).toBe(200);
      await res.text();
    });
    metrics["rendezvous.http.healthz_ms"] = {
      value: healthz.p50,
      unit: "ms",
      direction: "lower_is_better",
      suite: "rendezvous",
      category: "Rendezvous HTTP",
      description: "GET /healthz Worker latency in Miniflare/workerd",
      details: healthz,
    };

    // 2. Signaling register + cached get-peer + 1-RTT WebSocket push
    const pairToken = `BENCHTOKEN${crypto.randomUUID().replaceAll("-", "")}`;
    const peerA = { token: pairToken, publicKey: makePublicKey(1), port: 41_001 };
    const peerB = { token: pairToken, publicKey: makePublicKey(2), port: 41_002 };
    expect((await worker.fetch(makeRequest("/register", peerA, "203.0.113.10"), env)).status).toBe(204);
    expect((await worker.fetch(makeRequest("/register", peerB, "203.0.113.11"), env)).status).toBe(200);

    const registerRefresh = await sampleMs(3, 5, 10, async () => {
      const res = await worker.fetch(makeRequest("/register", peerA, "203.0.113.10"), env);
      expect(res.status).toBe(200);
      await res.text();
    });
    metrics["rendezvous.signaling.register_refresh_ms"] = {
      value: registerRefresh.p50,
      unit: "ms",
      direction: "lower_is_better",
      suite: "rendezvous",
      category: "Rendezvous Signaling DO",
      description: "POST /register SignalingRoom DO refresh latency",
      details: registerRefresh,
    };

    const getPeer = await sampleMs(3, 5, 10, async () => {
      const res = await worker.fetch(
        makeRequest("/get-peer", { token: pairToken, publicKey: peerA.publicKey }, "203.0.113.10"),
        env,
      );
      expect(res.status).toBe(200);
      await res.text();
    });
    metrics["rendezvous.signaling.get_peer_ms"] = {
      value: getPeer.p50,
      unit: "ms",
      direction: "lower_is_better",
      suite: "rendezvous",
      category: "Rendezvous Signaling DO",
      description: "POST /get-peer SignalingRoom DO in-memory cached lookup latency",
      details: getPeer,
    };

    const wsPush = await sampleMs(1, 5, 1, async () => {
      const pushToken = `PUSHTK${crypto.randomUUID().replaceAll("-", "")}`;
      const keyA = makePublicKey(11);
      const keyB = makePublicKey(12);
      const wsRes = await worker.fetch(
        new Request("https://rendezvous.example.test/signal/ws", {
          headers: {
            Upgrade: "websocket",
            Authorization: `Bearer ${pushToken}`,
            "CF-Connecting-IP": "203.0.113.15",
            "X-Signal-Public-Key": keyA,
            "X-Signal-Port": "42001",
          },
        }),
        env,
      );
      expect(wsRes.status).toBe(101);
      const ws = wsRes.webSocket!;
      ws.accept();
      const pushed = new Promise<void>((resolve) => {
        ws.addEventListener("message", (event) => {
          if (typeof event.data === "string" && JSON.parse(event.data).type === "peer") {
            resolve();
          }
        });
      });
      const regB = await worker.fetch(
        makeRequest("/register", { token: pushToken, publicKey: keyB, port: 42_002 }, "203.0.113.16"),
        env,
      );
      expect(regB.status).toBe(200);
      await regB.text();
      await pushed;
      ws.close(1000, "done");
    });
    metrics["rendezvous.signaling.ws_push_rtt_ms"] = {
      value: wsPush.p50,
      unit: "ms",
      direction: "lower_is_better",
      suite: "rendezvous",
      category: "Rendezvous Signaling DO",
      description: "1-RTT SignalingRoom WebSocket push peer exchange latency (0 polling)",
      details: wsPush,
    };

    // 3. WebSocket RendezvousRoom binary relay latency, zero serializeAttachment, & sustained burst
    const connectPeer = async (code: string, ip: string) => {
      const res = await worker.fetch(
        new Request(`https://rendezvous.example.test/room/${code}`, {
          headers: { Upgrade: "websocket", "CF-Connecting-IP": ip },
        }),
        env,
      );
      expect(res.status).toBe(101);
      const ws = res.webSocket!;
      ws.accept();
      return ws;
    };
    const nextBinaryLength = (ws: WebSocket) =>
      new Promise<number>((resolve) => {
        const handler = (event: MessageEvent) => {
          const data = event.data as unknown;
          if (typeof data !== "string") {
            ws.removeEventListener("message", handler);
            if (data instanceof Blob) {
              resolve(data.size);
            } else if (data && typeof (data as { byteLength?: unknown }).byteLength === "number") {
              resolve((data as { byteLength: number }).byteLength);
            } else if (data && typeof (data as { size?: unknown }).size === "number") {
              resolve((data as { size: number }).size);
            } else {
              resolve(-1);
            }
          }
        };
        ws.addEventListener("message", handler);
      });

    let alarmWritesDuringRelay = 0;
    let serializeCallsDuringRelay = 0;
    for (const [label, size] of [
      ["64b", 64],
      ["4kb", 4_096],
      ["64kb", 65_536],
    ] as const) {
      const roomCode = `BENCHROOM${crypto.randomUUID().replaceAll("-", "")}`;
      const wsA = await connectPeer(roomCode, "203.0.113.20");
      const wsB = await connectPeer(roomCode, "203.0.113.21");
      const roomStub = env.ROOMS.get(env.ROOMS.idFromName(roomCode));
      await runInDurableObject(roomStub, async (_instance, state) => {
        const origSetAlarm = state.storage.setAlarm.bind(state.storage);
        state.storage.setAlarm = (async (...args: Parameters<typeof origSetAlarm>) => {
          alarmWritesDuringRelay += 1;
          return origSetAlarm(...args);
        }) as typeof state.storage.setAlarm;
        for (const socket of state.getWebSockets()) {
          const origSerialize = socket.serializeAttachment.bind(socket);
          socket.serializeAttachment = ((attachment: unknown) => {
            serializeCallsDuringRelay += 1;
            return origSerialize(attachment);
          }) as typeof socket.serializeAttachment;
        }
      });

      const payload = new Uint8Array(size);
      for (let i = 0; i < size; i += 1) payload[i] = i & 0xff;
      const batchSize = size === 65_536 ? 4 : 10;
      const runs = size === 65_536 ? 3 : 5;
      const stats = await sampleMs(2, runs, batchSize, async () => {
        const received = nextBinaryLength(wsB);
        wsA.send(payload);
        const len = await received;
        expect(len).toBe(size);
      });
      const mbPerSec = stats.p50 > 0 ? round((size / 1_048_576) / (stats.p50 / 1_000)) : 0;
      metrics[`rendezvous.ws_relay.${label}_ms`] = {
        value: stats.p50,
        unit: "ms",
        direction: "lower_is_better",
        suite: "rendezvous",
        category: "Rendezvous WebSocket Relay",
        description: `RendezvousRoom DO binary WebSocket relay latency (${label} frame)`,
        details: { ...stats, frame_bytes: size, throughput_mb_s: mbPerSec },
      };
      wsA.close(1000, "done");
      wsB.close(1000, "done");
    }

    // Sustained binary burst throughput check (0 serializeAttachment, 0 alarm writes).
    {
      const burstRoom = `BURSTROOM${crypto.randomUUID().replaceAll("-", "")}`;
      const wsA = await connectPeer(burstRoom, "203.0.113.24");
      const wsB = await connectPeer(burstRoom, "203.0.113.25");
      const burstStub = env.ROOMS.get(env.ROOMS.idFromName(burstRoom));
      await runInDurableObject(burstStub, async (_instance, state) => {
        for (const socket of state.getWebSockets()) {
          const origSerialize = socket.serializeAttachment.bind(socket);
          socket.serializeAttachment = ((attachment: unknown) => {
            serializeCallsDuringRelay += 1;
            return origSerialize(attachment);
          }) as typeof socket.serializeAttachment;
        }
      });

      // 1) Direct DO handler sustained 300 x 16 KiB binary burst (measures DO fast-path cost).
      const doBurstFrames = 300;
      const doBurstBytes = 16 * 1024;
      let doElapsedMs = 0;
      await runInDurableObject(burstStub, async (instance, state) => {
        const [sender] = state.getWebSockets();
        const frame = new ArrayBuffer(doBurstBytes);
        await new Promise((resolve) => setTimeout(resolve, 0));
        const start = performance.now();
        for (let i = 0; i < doBurstFrames; i += 1) {
          await instance.webSocketMessage(sender, frame);
        }
        await new Promise((resolve) => setTimeout(resolve, 0));
        doElapsedMs = Math.max(performance.now() - start, 0.001);
      });
      const doBurstElapsedSec = doElapsedMs / 1_000;
      const doHandlerMsPerFrame = round(doElapsedMs / doBurstFrames);
      const doHandlerMsgsPerSec = round(doBurstFrames / doBurstElapsedSec);
      const doHandlerMbps = round(
        (doBurstFrames * doBurstBytes * 8) / (doBurstElapsedSec * 1_000_000),
      );
      metrics["rendezvous.ws_relay.do_handler_16kb_ms"] = {
        value: doHandlerMsPerFrame,
        unit: "ms",
        direction: "lower_is_better",
        suite: "rendezvous",
        category: "Rendezvous WebSocket Relay",
        description: "RendezvousRoom DO webSocketMessage binary fast-path latency (16 KiB frame, 300-frame burst)",
        details: {
          frames: doBurstFrames,
          frame_bytes: doBurstBytes,
          elapsed_ms: round(doElapsedMs),
          msgs_per_sec: doHandlerMsgsPerSec,
          mbps: doHandlerMbps,
        },
      };
      metrics["rendezvous.ws_relay.sustained_burst_msgs_per_sec"] = {
        value: doHandlerMsgsPerSec,
        unit: "msgs/s",
        direction: "higher_is_better",
        suite: "rendezvous",
        category: "Rendezvous WebSocket Relay",
        description: "Sustained binary burst message rate through RendezvousRoom DO fast path",
        details: { frames: doBurstFrames, frame_bytes: doBurstBytes, elapsed_ms: round(doElapsedMs) },
      };
      metrics["rendezvous.ws_relay.sustained_burst_mbps"] = {
        value: doHandlerMbps,
        unit: "Mbps",
        direction: "higher_is_better",
        suite: "rendezvous",
        category: "Rendezvous WebSocket Relay",
        description: "Sustained binary burst throughput through RendezvousRoom DO fast path",
        details: { frames: doBurstFrames, frame_bytes: doBurstBytes, elapsed_ms: round(doElapsedMs) },
      };
      wsA.close(1000, "done");
      wsB.close(1000, "done");
    }

    expect(alarmWritesDuringRelay).toBe(0);
    expect(serializeCallsDuringRelay).toBe(0);

    metrics["rendezvous.ws_relay.alarm_storage_writes"] = {
      value: alarmWritesDuringRelay,
      unit: "writes",
      direction: "lower_is_better",
      suite: "rendezvous",
      category: "Rendezvous WebSocket Relay",
      description: "DO storage setAlarm writes executed during sustained WebSocket message relay",
    };
    metrics["rendezvous.ws_relay.serialize_attachment_calls"] = {
      value: serializeCallsDuringRelay,
      unit: "calls",
      direction: "lower_is_better",
      suite: "rendezvous",
      category: "Rendezvous WebSocket Relay",
      description: "Per-frame serializeAttachment calls executed during sustained WebSocket binary relay",
    };

    // 4. BuildActivity ES256 JWT signing, isolate cache reuse, & immediate completion delivery
    const pair = (await crypto.subtle.generateKey(
      { name: "ECDSA", namedCurve: "P-256" },
      true,
      ["sign", "verify"],
    )) as CryptoKeyPair;
    const pkcs8 = new Uint8Array((await crypto.subtle.exportKey("pkcs8", pair.privateKey)) as ArrayBuffer);
    const keyBase64 = btoa(String.fromCharCode(...pkcs8));
    const signingEnv = {
      ...env,
      APNS_KEY_ID: "BENCHKEY",
      APNS_TEAM_ID: "BENCHTEAM",
      APNS_PRIVATE_KEY: keyBase64,
    };

    let jwtBytes = 0;
    const jwtStats = await sampleMs(2, 5, 25, async () => {
      const jwt = await providerToken(signingEnv, Date.now());
      jwtBytes = jwt.length;
    });
    metrics["rendezvous.apns.es256_jwt_sign_ms"] = {
      value: jwtStats.p50,
      unit: "ms",
      direction: "lower_is_better",
      suite: "rendezvous",
      category: "Build Activity APNs",
      description: "ES256 P-256 APNs provider JWT sign latency (cached P-256 key)",
      details: { ...jwtStats, jwt_bytes: jwtBytes },
    };

    const nowSeconds = Math.floor(Date.now() / 1000);
    const cachedJwtStats = await sampleMs(2, 5, 100, async () => {
      const jwt = await cachedProviderToken(signingEnv, nowSeconds);
      expect(jwt.length).toBeGreaterThan(50);
    });
    metrics["rendezvous.apns.cached_jwt_ms"] = {
      value: cachedJwtStats.p50,
      unit: "ms",
      direction: "lower_is_better",
      suite: "rendezvous",
      category: "Build Activity APNs",
      description: "Isolate-scoped cached APNs ES256 JWT lookup latency",
      details: cachedJwtStats,
    };

    // Immediate APNs completion delivery (0 alarm wait vs previous >= 1,000 ms).
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response(null, { status: 200 }));
    const immediateCompletionStats = await sampleMs(1, 5, 1, async () => {
      const stub = env.BUILD_ACTIVITIES.getByName(crypto.randomUUID());
      const rk = "joeblau/made/999002/1";
      await runInDurableObject(stub, async (_instance, state) => {
        const room = new BuildActivityRoom(state, signingEnv);
        expect(
          await room.register({
            runKey: rk,
            token: "cd".repeat(32),
            environment: "sandbox",
            bundleId: "app.blau.plotter",
          }),
        ).toBe(204);
        const nowSec = Date.now() / 1000;
        expect(
          await room.update(rk, {
            status: "completed",
            conclusion: "success",
            startedAt: nowSec - 30,
            finishedAt: nowSec,
            checkedAt: nowSec,
          }),
        ).toBe(202);
      });
    });
    expect(fetchSpy).toHaveBeenCalled();
    fetchSpy.mockRestore();
    metrics["rendezvous.build_activity.immediate_completion_ms"] = {
      value: immediateCompletionStats.p50,
      unit: "ms",
      direction: "lower_is_better",
      suite: "rendezvous",
      category: "Build Activity APNs",
      description: "Immediate APNs Live Activity completion delivery latency (no 1s alarm delay)",
      details: immediateCompletionStats,
    };

    const sampleState: BuildState = {
      status: "in_progress",
      startedAt: Math.floor(Date.now() / 1000) - 30,
      checkedAt: Math.floor(Date.now() / 1000),
    };
    const encodedPush = JSON.stringify(pushPayload(sampleState, Date.now()));
    expect(encodedPush.length).toBeLessThan(4096);

    const capability = "ab".repeat(32);
    const runKey = "joeblau/made/999001/1";
    const regReq = () =>
      new Request("https://rendezvous.test/live-activities/register", {
        method: "POST",
        headers: {
          authorization: `Bearer ${capability}`,
          "content-type": "application/json",
          "CF-Connecting-IP": "203.0.113.30",
        },
        body: JSON.stringify({ runKey, token: "cd".repeat(32), environment: "sandbox" }),
      });
    expect((await worker.fetch(regReq(), signingEnv)).status).toBe(204);

    let updateTick = 0;
    const baseCheckedAt = Math.floor(Date.now() / 1000) - 20;
    const updateStats = await sampleMs(2, 5, 5, async () => {
      updateTick += 1;
      const res = await worker.fetch(
        new Request("https://rendezvous.test/live-activities/update", {
          method: "POST",
          headers: {
            authorization: `Bearer ${capability}`,
            "content-type": "application/json",
            "CF-Connecting-IP": "203.0.113.30",
          },
          body: JSON.stringify({
            runKey,
            state: {
              status: "in_progress",
              startedAt: baseCheckedAt - 30,
              checkedAt: baseCheckedAt + updateTick,
            },
          }),
        }),
        signingEnv,
      );
      expect([202, 204]).toContain(res.status);
    });
    metrics["rendezvous.build_activity.update_ms"] = {
      value: updateStats.p50,
      unit: "ms",
      direction: "lower_is_better",
      suite: "rendezvous",
      category: "Build Activity APNs",
      description: "POST /live-activities/update (dual rate-limit + BuildActivityRoom SQLite DO)",
      details: updateStats,
    };

    console.log(`MADE_RENDEZVOUS_BENCH_JSON:${JSON.stringify({ version: 1, metrics })}`);
  }, 30_000);
});
