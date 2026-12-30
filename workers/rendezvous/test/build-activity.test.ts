import { env } from "cloudflare:workers";
import { reset, runInDurableObject } from "cloudflare:test";
import { afterEach, describe, expect, it, vi } from "vitest";
import worker from "../src/index";
import {
  BuildActivityRoom,
  cachedProviderToken,
  providerToken,
  pushPayload,
  validState,
  type BuildState,
} from "../src/build-activity";

const runKey = "blau/made/123/2";
const registration = { runKey, token: "ab".repeat(32), environment: "sandbox" as const };
const running = (): BuildState => ({ status: "in_progress", startedAt: Date.now() / 1000 - 60, checkedAt: Date.now() / 1000 });

async function signingEnvironment(
  environmentOverride: "production" | "development" | "test" = "production",
) {
  const pair = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]) as CryptoKeyPair;
  const bytes = new Uint8Array(await crypto.subtle.exportKey("pkcs8", pair.privateKey) as ArrayBuffer);
  return {
    publicKey: pair.publicKey,
    environment: {
      ...env,
      ENVIRONMENT: environmentOverride,
      APNS_KEY_ID: "TESTKEY",
      APNS_TEAM_ID: "TESTTEAM",
      APNS_PRIVATE_KEY: btoa(String.fromCharCode(...bytes)),
    },
  };
}

function request(
  operation: string,
  body: unknown,
  capability = "cd".repeat(32),
  extraHeaders: Record<string, string | null> = {},
  origin = "https://rendezvous.test",
) {
  const headers = new Headers({
    authorization: `Bearer ${capability}`,
    "content-type": "application/json",
    "CF-Connecting-IP": "203.0.113.12",
  });
  for (const [key, value] of Object.entries(extraHeaders)) {
    if (value === null) {
      headers.delete(key);
    } else {
      headers.set(key, value);
    }
  }
  return new Request(`${origin}/live-activities/${operation}`, {
    method: "POST",
    headers,
    body: JSON.stringify(body),
  });
}

interface StoredMonitor {
  token: string;
  bundleId?: string;
  expiresAt: number;
  latest?: BuildState;
  pending?: BuildState;
  failures: number;
  nextAttempt: number;
  lastDeliveredAt?: number;
  ended: boolean;
}
function read(state: DurableObjectState): StoredMonitor {
  const row = state.storage.sql.exec<{ value: string }>("SELECT value FROM monitor WHERE key = 'monitor'").one();
  return JSON.parse(row.value) as StoredMonitor;
}
function write(state: DurableObjectState, monitor: StoredMonitor) {
  state.storage.sql.exec("UPDATE monitor SET value = ? WHERE key = 'monitor'", JSON.stringify(monitor));
}
function room() { return env.BUILD_ACTIVITIES.getByName(crypto.randomUUID()); }

afterEach(async () => { vi.restoreAllMocks(); await reset(); });

describe("build activity API", () => {
  it("requires a capability and refuses malformed or oversized input", async () => {
    const { environment } = await signingEnvironment();
    expect((await worker.fetch(request("register", registration, "bad"), environment)).status).toBe(401);
    expect((await worker.fetch(request("register", { ...registration, token: "bad" }), environment)).status).toBe(400);
    expect((await worker.fetch(request("register", { ...registration, extra: "x".repeat(5000) }), environment)).status).toBe(400);
    expect((await worker.fetch(request("register", { ...registration, runKey: "blau/made/123/../../other" }), environment)).status).toBe(400);
    expect((await worker.fetch(request("register", { ...registration, bundleId: "com.evil.app" }), environment)).status).toBe(400);
    expect((await worker.fetch(request("register", { ...registration, app: "walkie", bundleId: "app.blau.plotter" }), environment)).status).toBe(400);
  });

  it("registers, binds one attempt, accepts an update and revokes without exposing credentials", async () => {
    const { environment } = await signingEnvironment();
    const registered = await worker.fetch(request("register", registration), environment);
    expect(registered.status).toBe(204);
    expect(await registered.text()).toBe("");
    expect((await worker.fetch(request("update", { runKey: "blau/made/123/1", state: running() }), environment)).status).toBe(409);
    expect((await worker.fetch(request("update", { runKey, state: running() }), environment)).status).toBe(202);
    expect((await worker.fetch(request("end", { runKey }), environment)).status).toBe(204);
  });

  it("accepts case-insensitive content-type and supports local-development source fallback", async () => {
    const { environment: prodEnv } = await signingEnvironment("production");
    const { environment: devEnv } = await signingEnvironment("development");

    // Case-insensitive Content-Type header (Application/JSON; charset=utf-8).
    const mixedCase = await worker.fetch(
      request("register", registration, "ef".repeat(32), {
        "content-type": "Application/JSON; charset=utf-8",
      }),
      prodEnv,
    );
    expect(mixedCase.status).toBe(204);

    // Missing CF-Connecting-IP rejected in production even on localhost.
    const prodNoIp = await worker.fetch(
      request("register", registration, "11".repeat(32), { "CF-Connecting-IP": null }, "http://localhost:8787"),
      prodEnv,
    );
    expect(prodNoIp.status).toBe(403);

    // Missing CF-Connecting-IP allowed on localhost in development/test.
    const devLocalhost = await worker.fetch(
      request("register", registration, "22".repeat(32), { "CF-Connecting-IP": null }, "http://localhost:8787"),
      devEnv,
    );
    expect(devLocalhost.status).toBe(204);

    // Missing CF-Connecting-IP still rejected for non-localhost in development.
    const devRemote = await worker.fetch(
      request("register", registration, "33".repeat(32), { "CF-Connecting-IP": null }, "https://rendezvous.test"),
      devEnv,
    );
    expect(devRemote.status).toBe(403);
  });

  it("rejects stale, future, inconsistent and unrecognized content state", () => {
    const now = Date.now() / 1000;
    expect(validState(running(), now)).toBe(true);
    expect(validState({ ...running(), checkedAt: now - 301 }, now)).toBe(false);
    expect(validState({ ...running(), checkedAt: now + 31 }, now)).toBe(false);
    expect(validState({ ...running(), status: "fake" }, now)).toBe(false);
    expect(validState({ ...running(), conclusion: "success" }, now)).toBe(false);
    expect(validState({ ...running(), status: "completed", finishedAt: now - 120 }, now)).toBe(false);
    expect(validState({ ...running(), arbitrary: "data" }, now)).toBe(false);
  });
});

describe("durable build delivery", () => {
  it("delivers fresh updates and completions immediately without a 1s alarm wait", async () => {
    const { environment } = await signingEnvironment();
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response(null, { status: 200 }));
    const stub = room();

    await runInDurableObject(stub, async (_instance, state) => {
      const activity = new BuildActivityRoom(state, environment);
      expect(await activity.register({ ...registration, bundleId: "app.blau.plotter" })).toBe(204);

      // Fresh in_progress update pushes immediately (0 alarm wait).
      const first = running();
      expect(await activity.update(runKey, first)).toBe(202);
      expect(fetchSpy).toHaveBeenCalledTimes(1);
      expect(read(state).pending).toBeUndefined();
      expect(read(state).ended).toBe(false);
      const [, firstInit] = fetchSpy.mock.calls[0];
      expect(new Headers(firstInit?.headers).get("apns-topic")).toBe("app.blau.plotter.push-type.liveactivity");

      // Rapid non-terminal update within < 1s is coalesced to alarm rather than spamming APNs.
      const rapid = { ...first, checkedAt: first.checkedAt + 0.2 };
      expect(await activity.update(runKey, rapid)).toBe(202);
      expect(fetchSpy).toHaveBeenCalledTimes(1);
      expect(read(state).pending).toEqual(rapid);

      // Completion bypasses the 1s throttle and pushes immediately with priority 10!
      const complete = {
        ...first,
        status: "completed",
        conclusion: "success",
        finishedAt: first.checkedAt + 0.5,
        checkedAt: first.checkedAt + 0.5,
      };
      expect(await activity.update(runKey, complete)).toBe(202);
      expect(fetchSpy).toHaveBeenCalledTimes(2);
      const [, secondInit] = fetchSpy.mock.calls[1];
      expect(new Headers(secondInit?.headers).get("apns-priority")).toBe("10");
      expect(new Headers(secondInit?.headers).get("apns-topic")).toBe("app.blau.plotter.push-type.liveactivity");
      expect(read(state).ended).toBe(true);
      expect(read(state).token).toBe("");
      expect(read(state).pending).toBeUndefined();
    });
  });

  it("delivers end() cancellation immediately without alarm delay", async () => {
    const { environment } = await signingEnvironment();
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response(null, { status: 200 }));
    const stub = room();

    await runInDurableObject(stub, async (_instance, state) => {
      const activity = new BuildActivityRoom(state, environment);
      expect(await activity.register({ ...registration, app: "copilot" })).toBe(204);
      expect(await activity.update(runKey, running())).toBe(202);
      expect(fetchSpy).toHaveBeenCalledTimes(1);

      expect(await activity.end(runKey)).toBe(204);
      expect(fetchSpy).toHaveBeenCalledTimes(2);
      const [, endInit] = fetchSpy.mock.calls[1];
      expect(new Headers(endInit?.headers).get("apns-topic")).toBe("app.blau.plotter.push-type.liveactivity");
      expect(JSON.parse(String(endInit?.body)).aps).toMatchObject({
        event: "end",
        "content-state": { status: "completed", conclusion: "cancelled" },
      });
      expect(read(state).ended).toBe(true);
      expect(read(state).token).toBe("");
    });
  });

  it("reuses the isolate-scoped ES256 key and JWT across multiple BuildActivityRoom instances", async () => {
    const { environment } = await signingEnvironment();
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response(null, { status: 200 }));
    const importSpy = vi.spyOn(crypto.subtle, "importKey");
    const signSpy = vi.spyOn(crypto.subtle, "sign");

    const stubA = room();
    const stubB = room();

    await runInDurableObject(stubA, async (_instance, state) => {
      const activity = new BuildActivityRoom(state, environment);
      await activity.register(registration);
      await activity.update(runKey, running());
    });
    await runInDurableObject(stubB, async (_instance, state) => {
      const activity = new BuildActivityRoom(state, environment);
      await activity.register({ ...registration, runKey: "blau/made/999/1" });
      await activity.update("blau/made/999/1", running());
    });

    expect(fetchSpy).toHaveBeenCalledTimes(2);
    expect(importSpy).toHaveBeenCalledTimes(1);
    expect(signSpy).toHaveBeenCalledTimes(1);
    const authA = new Headers(fetchSpy.mock.calls[0][1]?.headers).get("authorization");
    const authB = new Headers(fetchSpy.mock.calls[1][1]?.headers).get("authorization");
    expect(authA).toBe(authB);

    // After the 50-minute TTL expires, JWT refreshes without re-importing PKCS#8 key.
    const futureSeconds = Math.floor(Date.now() / 1000) + 51 * 60;
    const refreshed = await cachedProviderToken(environment, futureSeconds);
    expect(`bearer ${refreshed}`).not.toBe(authA);
    expect(importSpy).toHaveBeenCalledTimes(1);
    expect(signSpy).toHaveBeenCalledTimes(2);
  });

  it("coalesces updates and prevents replay or a terminal result regressing", async () => {
    const stub = room();
    await stub.register(registration);
    const first = running();
    await stub.update(runKey, first);
    const complete = { ...first, status: "completed", conclusion: "failure", checkedAt: first.checkedAt + 1, finishedAt: first.checkedAt };
    expect(await stub.update(runKey, complete)).toBe(202);
    expect(await stub.update(runKey, first)).toBe(204);
    expect(await stub.update(runKey, { ...first, checkedAt: first.checkedAt + 2 })).toBe(204);
    expect(await stub.update(runKey, { ...complete, conclusion: "success", checkedAt: first.checkedAt + 3 })).toBe(204);
    await runInDurableObject(stub, (_, state) => { expect(read(state).pending).toEqual(complete); });
  });

  it("rotates tokens without extending the eight-hour lifetime and prevents bundleId changes", async () => {
    const stub = room();
    await stub.register({ ...registration, bundleId: "app.blau.plotter" });
    const before = await runInDurableObject(stub, (_, state) => read(state).expiresAt);
    expect(await stub.register({ ...registration, token: "ef".repeat(32) })).toBe(204);
    await runInDurableObject(stub, (_, state) => {
      expect(read(state).token).toBe("ef".repeat(32));
      expect(read(state).bundleId).toBe("app.blau.plotter");
      expect(read(state).expiresAt).toBe(before);
    });
    expect(await stub.register({ ...registration, bundleId: "app.blau.copilot" })).toBe(409);
    expect(await stub.register({ ...registration, runKey: "blau/made/123/3" })).toBe(409);
  });

  it("retries APNs failures from durable state and sends the latest result to the rotated token", async () => {
    const { environment } = await signingEnvironment();
    const fetch = vi.spyOn(globalThis, "fetch").mockResolvedValueOnce(new Response(null, { status: 503 })).mockResolvedValueOnce(new Response(null, { status: 200 }));
    const stub = room();
    await stub.register(registration);
    await stub.update(runKey, running());
    await runInDurableObject(stub, async (_, state) => {
      await new BuildActivityRoom(state, environment).alarm();
      const saved = read(state);
      expect(saved.failures).toBe(1);
      expect(saved.nextAttempt).toBeGreaterThan(Date.now());
      expect(saved.pending?.status).toBe("in_progress");
    });
    await stub.register({ ...registration, token: "ef".repeat(32) });
    const complete = { ...running(), status: "completed", conclusion: "success", finishedAt: Date.now() / 1000 };
    await stub.update(runKey, complete);
    await runInDurableObject(stub, async (_, state) => {
      write(state, { ...read(state), nextAttempt: 0 });
      await new BuildActivityRoom(state, environment).alarm();
      const saved = read(state);
      expect(saved.ended).toBe(true);
      expect(saved.pending).toBeUndefined();
      expect(saved.token).toBe("");
    });
    expect(fetch).toHaveBeenCalledTimes(2);
    const [url, init] = fetch.mock.calls[1];
    expect(url).toBe(`https://api.sandbox.push.apple.com/3/device/${"ef".repeat(32)}`);
    expect(new Headers(init?.headers).get("apns-topic")).toBe("app.blau.copilot.push-type.liveactivity");
    expect(new Headers(init?.headers).get("apns-priority")).toBe("10");
    expect(JSON.parse(String(init?.body)).aps).toMatchObject({ event: "end", "content-state": complete });
    expect(await stub.update(runKey, running())).toBe(410);
  });

  it("drops an invalid APNs token on 410 or 400 BadDeviceToken, but keeps token on transient 400", async () => {
    const { environment } = await signingEnvironment();

    // 410 Unregistered -> permanent end & token wipe.
    const fetch410 = vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response(null, { status: 410 }));
    const stub410 = room();
    await stub410.register(registration);
    await stub410.update(runKey, running());
    await runInDurableObject(stub410, async (_, state) => {
      const instance = new BuildActivityRoom(state, environment);
      await instance.alarm();
      await instance.alarm();
      expect(read(state).ended).toBe(true);
      expect(read(state).token).toBe("");
    });
    expect(fetch410).toHaveBeenCalledTimes(1);
    fetch410.mockRestore();

    // 400 BadDeviceToken -> permanent end & token wipe.
    const fetchBadToken = vi.spyOn(globalThis, "fetch").mockImplementation(
      async () =>
        new Response(JSON.stringify({ reason: "BadDeviceToken" }), { status: 400 }),
    );
    const stubBadToken = room();
    await stubBadToken.register(registration);
    await stubBadToken.update(runKey, running());
    await runInDurableObject(stubBadToken, async (_, state) => {
      await new BuildActivityRoom(state, environment).alarm();
      expect(read(state).ended).toBe(true);
      expect(read(state).token).toBe("");
    });
    expect(fetchBadToken).toHaveBeenCalledTimes(1);
    fetchBadToken.mockRestore();

    // Transient/recoverable 400 (e.g., IdleTimeout) -> does NOT end or wipe token; retries!
    let transientCalls = 0;
    const fetchTransient400 = vi
      .spyOn(globalThis, "fetch")
      .mockImplementation(async () => {
        transientCalls += 1;
        return transientCalls === 1
          ? new Response(JSON.stringify({ reason: "IdleTimeout" }), { status: 400 })
          : new Response(null, { status: 200 });
      });
    const stubTransient = room();
    await stubTransient.register(registration);
    await stubTransient.update(runKey, running());
    await runInDurableObject(stubTransient, async (_, state) => {
      const instance = new BuildActivityRoom(state, environment);
      await instance.alarm();
      const afterFail = read(state);
      expect(afterFail.ended).toBe(false);
      expect(afterFail.token).toBe(registration.token);
      expect(afterFail.failures).toBe(1);
      expect(afterFail.pending).toBeDefined();

      write(state, { ...afterFail, nextAttempt: 0 });
      await instance.alarm();
      expect(read(state).ended).toBe(false);
      expect(read(state).pending).toBeUndefined();
      expect(read(state).failures).toBe(0);
    });
    expect(fetchTransient400).toHaveBeenCalledTimes(2);
  });

  it("deletes expired records and cached provider tokens without sending a push", async () => {
    const fetch = vi.spyOn(globalThis, "fetch");
    const stub = room();
    await stub.register(registration);
    await runInDurableObject(stub, async (instance, state) => {
      write(state, { ...read(state), expiresAt: Date.now() - 1 });
      expect(await instance.update(runKey, running())).toBe(410);
      await instance.alarm();
      expect(state.storage.sql.exec("SELECT * FROM monitor").toArray()).toHaveLength(0);
      expect(await state.storage.getAlarm()).toBeNull();
    });
    expect(fetch).not.toHaveBeenCalled();
  });
});

describe("APNs wire format", () => {
  it("uses epoch seconds and different stale/dismissal dates for active and finished builds", () => {
    const state = running();
    expect(pushPayload(state, 100).aps).toMatchObject({ timestamp: 100, event: "update", "stale-date": Math.floor(state.checkedAt + 120), "content-state": state });
    const complete = { ...state, status: "completed", conclusion: "success" };
    expect(pushPayload(complete, 100).aps).toMatchObject({ timestamp: 100, event: "end", "dismissal-date": 1000 });
    expect(JSON.stringify(pushPayload(complete, 100)).length).toBeLessThan(4096);
  });

  it("signs provider tokens with a verifiable ES256 signature", async () => {
    const { environment, publicKey } = await signingEnvironment();
    const token = await providerToken(environment, 1234);
    const [header, payload, signature] = token.split(".");
    const decode = (value: string) => Uint8Array.from(atob(value.replaceAll("-", "+").replaceAll("_", "/")), c => c.charCodeAt(0));
    expect(JSON.parse(new TextDecoder().decode(decode(header)))).toEqual({ alg: "ES256", kid: "TESTKEY" });
    expect(JSON.parse(new TextDecoder().decode(decode(payload)))).toEqual({ iss: "TESTTEAM", iat: 1234 });
    expect(await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, publicKey, decode(signature), new TextEncoder().encode(`${header}.${payload}`))).toBe(true);
  });
});
