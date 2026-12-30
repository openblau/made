import { env } from "cloudflare:workers";
import { reset, runInDurableObject } from "cloudflare:test";
import { afterEach, describe, expect, it, vi } from "vitest";
import worker from "../src/index";
import { validState, type BuildState } from "../src/build-activity";

function generator(seed: number): () => number {
  return () => {
    seed = (Math.imul(seed, 1_664_525) + 1_013_904_223) >>> 0;
    return seed / 0x1_0000_0000;
  };
}

function generatedValue(random: () => number, depth = 0): unknown {
  const choice = Math.floor(random() * (depth === 3 ? 5 : 7));
  if (choice === 0) return null;
  if (choice === 1) return random() < 0.5;
  if (choice === 2) return [0, -1, 1.5, Number.MAX_VALUE, Number.NaN][Math.floor(random() * 5)];
  if (choice === 3) {
    const alphabet = ["a", '"', "\\", "\u0000", "é", "💣", "\ud800"];
    return Array.from({ length: Math.floor(random() * 40) }, () => alphabet[Math.floor(random() * alphabet.length)]).join("");
  }
  if (choice === 4) return [0, -1, 65_535, 65_536, 1_800_000_000][Math.floor(random() * 5)];
  if (choice === 5) return Array.from({ length: Math.floor(random() * 6) }, () => generatedValue(random, depth + 1));
  const value = Object.create(null) as Record<string, unknown>;
  const keys = ["token", "publicKey", "port", "runKey", "state", "status", "checkedAt", "__proto__"];
  for (let index = 0; index < Math.floor(random() * 6); index += 1) {
    value[keys[Math.floor(random() * keys.length)]] = generatedValue(random, depth + 1);
  }
  return value;
}

function rawBody(random: () => number, index: number): string {
  if (index === 0) return "";
  if (index === 1) return "{";
  if (index === 2) return "\u0000";
  if (index === 3) return "[".repeat(2_000);
  if (index === 4) return "x".repeat(4_097);
  if (index % 5 === 0) return JSON.stringify(generatedValue(random))?.slice(0, -1) ?? "undefined";
  return JSON.stringify(generatedValue(random)) ?? "undefined";
}

async function signingEnvironment() {
  const pair = await crypto.subtle.generateKey(
    { name: "ECDSA", namedCurve: "P-256" },
    true,
    ["sign"],
  ) as CryptoKeyPair;
  const bytes = new Uint8Array(await crypto.subtle.exportKey("pkcs8", pair.privateKey) as ArrayBuffer);
  return {
    ...env,
    APNS_KEY_ID: "FUZZKEY",
    APNS_TEAM_ID: "FUZZTEAM",
    APNS_PRIVATE_KEY: btoa(String.fromCharCode(...bytes)),
  };
}

afterEach(async () => {
  await reset();
});

describe("bounded untrusted-input fuzz regressions", () => {
  it("handles 256 deterministic signaling bodies without a server error", async () => {
    const random = generator(0x51_49_4e_41);
    for (let index = 0; index < 256; index += 1) {
      const body = rawBody(random, index);
      const response = await worker.fetch(new Request(`https://rendezvous.test/${index % 2 === 0 ? "register" : "get-peer"}`, {
        method: "POST",
        headers: {
          "CF-Connecting-IP": `signaling-fuzz-${index}`,
          "content-type": "application/json",
        },
        body,
      }), env);
      expect(response.status, `signaling input ${index}: ${JSON.stringify(body)}`).toBeLessThan(500);
    }
  });

  it("handles 256 deterministic build-activity bodies without a server error", async () => {
    const environment = await signingEnvironment();
    const random = generator(0x42_55_49_4c);
    const operations = ["register", "update", "end"];
    for (let index = 0; index < 256; index += 1) {
      const body = rawBody(random, index);
      const capability = Array.from({ length: 64 }, () => "0123456789abcdef"[Math.floor(random() * 16)]).join("");
      const response = await worker.fetch(new Request(`https://rendezvous.test/live-activities/${operations[index % operations.length]}`, {
        method: "POST",
        headers: {
          authorization: `Bearer ${capability}`,
          "CF-Connecting-IP": `build-fuzz-${index}`,
          "content-type": "application/json",
        },
        body,
      }), environment);
      expect(response.status, `build input ${index}: ${JSON.stringify(body)}`).toBeLessThan(500);
    }
  });

  it("validates 1,000 generated content states without throwing", () => {
    const random = generator(0x53_54_41_54);
    const now = 1_800_000_000;
    for (let index = 0; index < 1_000; index += 1) {
      const value = generatedValue(random);
      expect(validState(value, now), `state input ${index}: ${JSON.stringify(value)}`).toBeTypeOf("boolean");
    }
  });

  it("keeps generated terminal build updates replay-safe", async () => {
    const random = generator(0x45_4e_44_21);
    const stub = env.BUILD_ACTIVITIES.getByName("bounded-fuzz-terminal-state");
    const runKey = "blau/made/123/2";
    const registration = { runKey, token: "ab".repeat(32), environment: "sandbox" as const };
    expect(await stub.register(registration)).toBe(204);
    const startedAt = Date.now() / 1000 - 100;
    let latest: BuildState = { status: "in_progress", startedAt, checkedAt: startedAt + 1 };
    expect(await stub.update(runKey, latest)).toBe(202);
    for (let index = 0; index < 64; index += 1) {
      const checkedAt = latest.checkedAt + Math.floor(random() * 5) - 2;
      const state: BuildState = { status: "in_progress", startedAt, checkedAt };
      const status = await stub.update(runKey, state);
      expect([202, 204]).toContain(status);
      if (status === 202) latest = state;
    }
    const complete: BuildState = {
      status: "completed",
      conclusion: "success",
      startedAt,
      finishedAt: latest.checkedAt + 1,
      checkedAt: latest.checkedAt + 1,
    };
    expect(await stub.update(runKey, complete)).toBe(202);
    for (let index = 0; index < 64; index += 1) {
      const state: BuildState = {
        status: index % 2 === 0 ? "completed" : "in_progress",
        ...(index % 2 === 0 ? { conclusion: "failure", finishedAt: complete.checkedAt + index } : {}),
        startedAt,
        checkedAt: complete.checkedAt + index + 1,
      };
      expect(await stub.update(runKey, state)).toBe(204);
    }
    await runInDurableObject(stub, (_, state) => {
      const row = state.storage.sql.exec<{ value: string }>("SELECT value FROM monitor WHERE key = 'monitor'").one();
      expect(JSON.parse(row.value).latest).toEqual(complete);
    });
  });

  it("relays 40 deterministic text and binary frames within the rate bounds", async () => {
    const random = generator(0x57_45_42_53);
    const code = "ABCDEFGH0123456789abcdef0123456789abcdef";
    const upgrade = () => worker.fetch(new Request(`https://rendezvous.test/room/${code}`, {
      headers: { "CF-Connecting-IP": "203.0.113.250", Upgrade: "websocket" },
    }), env);
    const first = await upgrade();
    const second = await upgrade();
    expect(first.status).toBe(101);
    expect(second.status).toBe(101);
    const sender = first.webSocket;
    const receiver = second.webSocket;
    expect(sender).toBeDefined();
    expect(receiver).toBeDefined();
    if (receiver) receiver.binaryType = "arraybuffer";
    sender?.accept();
    receiver?.accept();

    let received = 0;
    receiver?.addEventListener("message", (event) => {
      if (typeof event.data === "string" && event.data.startsWith("frame-")) received += 1;
      if (event.data instanceof ArrayBuffer && new DataView(event.data).getUint32(0) < 40) received += 1;
      if (ArrayBuffer.isView(event.data) && new DataView(event.data.buffer, event.data.byteOffset, event.data.byteLength).getUint32(0) < 40) received += 1;
    });
    for (let index = 0; index < 40; index += 1) {
      if (index % 2 === 0) {
        sender?.send(`frame-${index}:${"é💣".repeat(Math.floor(random() * 100))}`);
      } else {
        const bytes = new Uint8Array(4 + Math.floor(random() * 1_000));
        new DataView(bytes.buffer).setUint32(0, index);
        for (let offset = 4; offset < bytes.length; offset += 1) bytes[offset] = Math.floor(random() * 256);
        sender?.send(bytes);
      }
    }
    await vi.waitFor(() => expect(received).toBe(40), { timeout: 4_000 });
    sender?.close();
    receiver?.close();
  });
});
