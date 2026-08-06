import { afterEach, describe, expect, it, vi } from "vitest";
import { VerificationException } from "@apple/app-store-server-library";
import {
  callGoogle,
  handleRequest,
  type DecodedEntitlement,
  type Deps,
  type Env,
} from "../src/index";

const env: Env = {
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
    ...overrides,
  };
}

function deps(overrides: Partial<Deps> = {}): Deps {
  return {
    verifyTransaction: async () => entitled(),
    translate: async () => "食",
    now: () => NOW,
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
          throw new VerificationException(1);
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
