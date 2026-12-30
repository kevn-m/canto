import { readFileSync } from "node:fs";
import { afterEach, describe, expect, it, vi } from "vitest";
import {
  callGoogle,
  handleRequest,
  TransactionVerificationError,
  type DecodedEntitlement,
  type Deps,
  type Env,
} from "../src/index";
import { DailyUsage } from "../src/usage";
import { deleteExpired } from "../src/words";

// Real DailyUsage objects over an in-memory store, one per name.
function fakeDailyUsage() {
  const objects = new Map<string, DailyUsage>();
  const alarms: number[] = [];
  return {
    alarms,
    names: () => [...objects.keys()],
    idFromName: (name: string) => name,
    get(id: unknown) {
      const name = id as string;
      if (!objects.has(name)) {
        const data = new Map<string, unknown>();
        const storage = {
          kv: {
            get: <T>(key: string) => data.get(key) as T | undefined,
            put: (key: string, value: unknown) => void data.set(key, value),
          },
          setAlarm: async (time: number) => void alarms.push(time),
          deleteAll: async () => data.clear(),
        };
        objects.set(name, new DailyUsage({ storage }, {}));
      }
      return objects.get(name)!;
    },
  };
}

// D1's interface over a real in-memory SQLite with the real migration.
function fakeWords() {
  // Vite can't resolve "node:sqlite" as an import.
  const { DatabaseSync } = process.getBuiltinModule("node:sqlite");
  const sqlite = new DatabaseSync(":memory:");
  sqlite.exec(readFileSync(new URL("../migrations/0001_words.sql", import.meta.url), "utf8"));
  const statement = (sql: string, values: any[] = []): D1PreparedStatement => ({
    bind: (...bound) => statement(sql, bound),
    first: async <T>() => (sqlite.prepare(sql).get(...values) ?? null) as T | null,
    run: async () => sqlite.prepare(sql).run(...values),
  });
  return {
    prepare: (sql: string) => statement(sql),
    batch: (statements: D1PreparedStatement[]) => Promise.all(statements.map((s) => s.run())),
    rows: (sql: string) => sqlite.prepare(sql).all().map((row) => ({ ...row })),
  };
}

const brokenWords: D1Database = {
  prepare: () => {
    throw new Error("database down");
  },
  batch: async () => {
    throw new Error("database down");
  },
};

const env: Env = {
  get WORDS() {
    return fakeWords();
  },
  BURST_LIMITER: { limit: async () => ({ success: true }) },
  DAILY_USAGE: { idFromName: (name) => name, get: () => ({ reserve: async () => true }) },
  TRANSLATE_API_KEY: "test-key",
  BUNDLE_ID: "com.kevinmok.jyutkeep",
  PRODUCT_ID: "com.kevinmok.jyutkeep.pick.monthly",
  APP_APPLE_ID: "6792898946",
};

const NOW = 1_800_000_000_000;

function entitled(overrides: Partial<DecodedEntitlement> = {}): DecodedEntitlement {
  return {
    productId: env.PRODUCT_ID,
    expiresDate: NOW + 86_400_000,
    originalTransactionId: "2000000000000001",
    environment: "Production",
    ...overrides,
  };
}

function deps(overrides: Partial<Deps> = {}): Deps {
  return {
    verifyTransaction: async () => entitled(),
    translate: async () => "食",
    now: () => NOW,
    afterResponse: () => {},
    ...overrides,
  };
}

function post(body: unknown, init: RequestInit = {}): Request {
  return new Request("https://proxy.test/translate", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: typeof body === "string" ? body : JSON.stringify(body),
    ...init,
  });
}

async function expectError(response: Response, status: number, code: string) {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error: code });
  expect(response.headers.get("Cache-Control")).toBe("no-store");
  expect(response.headers.get("Content-Type")).toBe("application/json");
}

describe("valid request", () => {
  it("translates for a verified, entitled transaction", async () => {
    const response = await handleRequest(post({ q: "eat", jws: "sig" }), env, deps());
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ characters: "食" });
    expect(response.headers.get("Cache-Control")).toBe("no-store");
  });

  it("trims the query before translating", async () => {
    const translate = vi.fn(async () => "食");
    await handleRequest(post({ q: "  eat \n", jws: "sig" }), env, deps({ translate }));
    expect(translate).toHaveBeenCalledWith(env, "eat");
  });
});

describe("request validation (400 invalid_request)", () => {
  const cases: Array<[string, Request]> = [
    ["GET method", new Request("https://proxy.test/translate")],
    ["missing content type", post({ q: "eat", jws: "s" }, { headers: {} })],
    ["bad JSON", post("{not json")],
    ["non-object body", post('"eat"')],
    ["missing q", post({ jws: "s" })],
    ["missing jws", post({ q: "eat" })],
    ["empty jws", post({ q: "eat", jws: "" })],
    ["empty q after trim", post({ q: "   ", jws: "s" })],
    ["61 code points", post({ q: "a".repeat(61), jws: "s" })],
    ["body over 16 KiB", post({ q: "eat", jws: "x".repeat(17_000) })],
  ];

  for (const [name, request] of cases) {
    it(name, async () => {
      const verifyTransaction = vi.fn();
      const response = await handleRequest(request, env, deps({ verifyTransaction }));
      await expectError(response, 400, "invalid_request");
      expect(verifyTransaction).not.toHaveBeenCalled();
    });
  }

  it("accepts exactly 60 code points", async () => {
    const response = await handleRequest(
      post({ q: "食".repeat(60), jws: "s" }),
      env,
      deps(),
    );
    expect(response.status).toBe(200);
  });
});

describe("entitlement", () => {
  it("maps an Apple verification failure to 401 (tampered JWS)", async () => {
    const response = await handleRequest(
      post({ q: "eat", jws: "tampered" }),
      env,
      deps({
        verifyTransaction: async () => {
          throw new TransactionVerificationError(1);
        },
      }),
    );
    await expectError(response, 401, "invalid_transaction");
  });

  const notEntitled: Array<[string, DecodedEntitlement]> = [
    ["wrong product", entitled({ productId: "com.other.app.sub" })],
    ["expired", entitled({ expiresDate: NOW - 1 })],
    ["missing expiry", entitled({ expiresDate: undefined })],
    ["revoked", entitled({ revocationDate: NOW - 1000 })],
    ["missing subscriber id", entitled({ originalTransactionId: undefined })],
  ];

  for (const [name, decoded] of notEntitled) {
    it(`${name} is 403 and never reaches Google`, async () => {
      const translate = vi.fn();
      const response = await handleRequest(
        post({ q: "eat", jws: "sig" }),
        env,
        deps({ verifyTransaction: async () => decoded, translate }),
      );
      await expectError(response, 403, "not_entitled");
      expect(translate).not.toHaveBeenCalled();
    });
  }

  it("maps an unexpected verifier error to 502", async () => {
    const response = await handleRequest(
      post({ q: "eat", jws: "sig" }),
      env,
      deps({
        verifyTransaction: async () => {
          throw new Error("runtime blew up");
        },
      }),
    );
    await expectError(response, 502, "translation_unavailable");
  });
});

describe("usage limits", () => {
  const SIXTY = "a ".repeat(29) + "aa";

  function send(
    limited: Env,
    { q = SIXTY, now = NOW, ...entitlement }: { q?: string; now?: number } & Partial<DecodedEntitlement> = {},
    translate: Deps["translate"] = async () => "食",
  ) {
    return handleRequest(
      post({ q, jws: "sig" }),
      limited,
      deps({
        verifyTransaction: async () => entitled({ expiresDate: NOW * 2, ...entitlement }),
        translate,
        now: () => now,
      }),
    );
  }

  function withUsage() {
    const usage = fakeDailyUsage();
    return { usage, limited: { ...env, DAILY_USAGE: usage } };
  }

  it("allows exactly 5,000 characters a day, then logs and returns 429 without calling Google", async () => {
    const { limited } = withUsage();
    for (let i = 0; i < 83; i++) expect((await send(limited)).status).toBe(200);
    expect((await send(limited, { q: "a ".repeat(9) + "aa" })).status).toBe(200);
    const log = vi.spyOn(console, "log");
    const translate = vi.fn();
    await expectError(await send(limited, { q: "a" }, translate), 429, "quota_exceeded");
    expect(translate).not.toHaveBeenCalled();
    expect(log.mock.calls).toEqual([["translate_proxy_subscriber_daily_limit"]]);
    log.mockRestore();
  });

  it("one subscriber's limit does not affect another", async () => {
    const { limited } = withUsage();
    for (let i = 0; i < 84; i++) await send(limited);
    expect((await send(limited)).status).toBe(429);
    expect((await send(limited, { originalTransactionId: "other" })).status).toBe(200);
  });

  it("starts again the next UTC day, even if the cleanup alarm is late", async () => {
    const { limited } = withUsage();
    for (let i = 0; i < 84; i++) await send(limited);
    expect((await send(limited, { now: NOW + 86_400_000 })).status).toBe(200);
  });

  it("schedules one cleanup at the next UTC midnight and it erases the count", async () => {
    const { usage, limited } = withUsage();
    await send(limited);
    await send(limited);
    expect(usage.alarms).toEqual([Date.UTC(2027, 0, 16)]);
    const object = usage.get(usage.names()[0]);
    expect(await object.reserve(1_000, 1_000, NOW)).toBe(false);
    await object.alarm();
    expect(await object.reserve(1_000, 1_000, NOW)).toBe(true);
  });

  it("sandbox purchases share 4,000 characters and never touch production", async () => {
    const { limited } = withUsage();
    const statuses: number[] = [];
    for (let i = 0; i < 67; i++) {
      const response = await send(limited, {
        environment: "Sandbox",
        originalTransactionId: `sandbox-${Math.floor(i / 10)}`,
      });
      statuses.push(response.status);
    }
    expect(statuses.filter((status) => status === 200)).toHaveLength(66);
    expect(statuses[66]).toBe(429);
    expect((await send(limited)).status).toBe(200);
  });

  it("stores a hash, never Apple's id", async () => {
    const { usage, limited } = withUsage();
    await send(limited);
    expect(usage.names()).toEqual([expect.stringMatching(/^[0-9a-f]{64}$/)]);
  });

  it("a burst is 503 so the app offers Retry, and costs no daily characters", async () => {
    const { usage, limited } = withUsage();
    const translate = vi.fn();
    const response = await send(
      { ...limited, BURST_LIMITER: { limit: async () => ({ success: false }) } },
      {},
      translate,
    );
    await expectError(response, 503, "rate_limited");
    expect(translate).not.toHaveBeenCalled();
    expect(usage.names()).toEqual([]);
  });

  it("still translates when both limiters are broken", async () => {
    const broken = async () => {
      throw new Error("limiter down");
    };
    const response = await send({
      ...env,
      BURST_LIMITER: { limit: broken },
      DAILY_USAGE: { idFromName: (name) => name, get: () => ({ reserve: broken }) },
    });
    expect(response.status).toBe(200);
  });
});

describe("stored words", () => {
  async function look(
    words: D1Database,
    q: string,
    { now = NOW, translate = vi.fn(async () => "食"), ...entitlement }: {
      now?: number;
      translate?: Deps["translate"];
    } & Partial<DecodedEntitlement> = {},
    overrides: Partial<Env> = {},
  ) {
    const pending: Promise<unknown>[] = [];
    const response = await handleRequest(
      post({ q, jws: "sig" }),
      { ...env, ...overrides, WORDS: words },
      deps({
        verifyTransaction: async () => entitled({ expiresDate: NOW * 2, ...entitlement }),
        translate,
        now: () => now,
        afterResponse: (work) => void pending.push(work),
      }),
    );
    await Promise.all(pending);
    return { response, translate };
  }

  it("answers a repeat from the database, free of the daily limit, and counts both", async () => {
    const words = fakeWords();
    await look(words, "eat");
    const full = { idFromName: (name: string) => name, get: () => ({ reserve: async () => false }) };
    const { response, translate } = await look(
      words,
      "eat",
      { originalTransactionId: "other" },
      { DAILY_USAGE: full },
    );
    expect(await response.json()).toEqual({ characters: "食" });
    expect(translate).not.toHaveBeenCalled();
    expect(words.rows("SELECT * FROM word_counts")).toEqual([
      { word: "eat", month: "2027-01", sandbox: 0, lookups: 2 },
    ]);
  });

  it("caches Polish and polish apart but counts them together", async () => {
    const words = fakeWords();
    await look(words, "Polish");
    const { translate } = await look(words, "polish");
    expect(translate).toHaveBeenCalled();
    expect(words.rows("SELECT word, lookups FROM word_counts")).toEqual([
      { word: "polish", lookups: 2 },
    ]);
  });

  it("counts sandbox lookups separately", async () => {
    const words = fakeWords();
    await look(words, "eat");
    await look(words, "eat", { environment: "Sandbox" });
    expect(words.rows("SELECT sandbox, lookups FROM word_counts ORDER BY sandbox")).toEqual([
      { sandbox: 0, lookups: 1 },
      { sandbox: 1, lookups: 1 },
    ]);
  });

  for (const q of ["call Jane Smith", "0412345678", "jane@example.com", "abc123"]) {
    it(`never stores "${q}"`, async () => {
      const words = fakeWords();
      expect((await look(words, q)).response.status).toBe(200);
      expect(words.rows("SELECT * FROM translations")).toEqual([]);
      expect(words.rows("SELECT * FROM word_counts")).toEqual([]);
    });
  }

  it("stores nothing when Google fails", async () => {
    const words = fakeWords();
    const translate = async () => {
      throw new Error("google down");
    };
    await look(words, "eat", { translate });
    expect(words.rows("SELECT * FROM translations")).toEqual([]);
    expect(words.rows("SELECT * FROM word_counts")).toEqual([]);
  });

  it("still translates when the database is down or hangs", async () => {
    expect((await look(brokenWords, "eat")).response.status).toBe(200);
    const working = fakeWords();
    const hanging: D1Database = {
      batch: working.batch,
      prepare: (sql) =>
        sql.startsWith("SELECT")
          ? { ...working.prepare(sql), bind: () => ({ ...working.prepare(sql), first: () => new Promise(() => {}) }) }
          : working.prepare(sql),
    };
    expect((await look(hanging, "eat")).response.status).toBe(200);
  });

  it("asks Google again after 30 days", async () => {
    const words = fakeWords();
    await look(words, "eat");
    const { translate } = await look(words, "eat", { now: NOW + 30 * 86_400_000 });
    expect(translate).toHaveBeenCalled();
  });

  it("the daily job deletes answers after 30 days and counts after a year", async () => {
    const words = fakeWords();
    await look(words, "eat");
    await deleteExpired(words, NOW + 29 * 86_400_000);
    expect(words.rows("SELECT * FROM translations")).toHaveLength(1);
    await deleteExpired(words, NOW + 30 * 86_400_000);
    expect(words.rows("SELECT * FROM translations")).toEqual([]);
    expect(words.rows("SELECT * FROM word_counts")).toHaveLength(1);
    await deleteExpired(words, NOW + 400 * 86_400_000);
    expect(words.rows("SELECT * FROM word_counts")).toEqual([]);
  });
});

describe("Google upstream via callGoogle", () => {
  afterEach(() => vi.unstubAllGlobals());

  function stubGoogle(response: Response | Error) {
    vi.stubGlobal(
      "fetch",
      vi.fn(async () => {
        if (response instanceof Error) throw response;
        return response;
      }),
    );
  }

  function run(): Promise<Response> {
    return handleRequest(post({ q: "eat", jws: "sig" }), env, deps({ translate: callGoogle }));
  }

  it("parses and trims the first translation", async () => {
    stubGoogle(
      new Response(JSON.stringify({ data: { translations: [{ translatedText: " 食 " }] } })),
    );
    const response = await run();
    expect(await response.json()).toEqual({ characters: "食" });
  });

  it("maps dailyLimitExceeded to 429", async () => {
    stubGoogle(
      new Response(
        JSON.stringify({ error: { errors: [{ reason: "dailyLimitExceeded" }] } }),
        { status: 403 },
      ),
    );
    await expectError(await run(), 429, "quota_exceeded");
  });

  const unavailable: Array<[string, Response | Error]> = [
    ["timeout/transport failure", new Error("aborted")],
    ["other Google error status", new Response("{}", { status: 500 })],
    ["malformed body", new Response("not json")],
    ["empty translation", new Response(JSON.stringify({ data: { translations: [{ translatedText: "  " }] } }))],
  ];

  for (const [name, googleResponse] of unavailable) {
    it(`${name} is 502`, async () => {
      stubGoogle(googleResponse);
      await expectError(await run(), 502, "translation_unavailable");
    });
  }
});
