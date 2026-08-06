// Stateless translate proxy (ADR 0019, tech-plan "API Endpoint").
// Verifies an Apple subscription JWS with Apple's own library, then forwards
// one word to Google Translate. Stores nothing, logs status classes only.
import { Buffer } from "node:buffer";
// Raw DER bytes via the wrangler "Data" rule.
import rootG2 from "../certs/AppleRootCA-G2.cer";
import rootG3 from "../certs/AppleRootCA-G3.cer";

// Apple's library (via jsrsasign) generates random values at module load,
// which Workers forbids in global scope — so it loads lazily inside the
// first request and is cached for the isolate's lifetime.
let appleLib: typeof import("@apple/app-store-server-library") | undefined;
async function apple() {
  return (appleLib ??= await import("@apple/app-store-server-library"));
}

// Verification failures surface as this class so handleRequest can map them
// to 401 without holding Apple's lazily-loaded VerificationException type.
export class TransactionVerificationError extends Error {
  constructor(readonly status: number | string = "unknown") {
    super("transaction verification failed");
  }
}

export interface Env {
  TRANSLATE_API_KEY: string;
  BUNDLE_ID: string;
  PRODUCT_ID: string;
  APP_APPLE_ID: string;
}

export interface DecodedEntitlement {
  productId?: string;
  expiresDate?: number;
  revocationDate?: number;
}

// Injection seams for tests; the default export wires the real ones.
export interface Deps {
  verifyTransaction: (env: Env, jws: string) => Promise<DecodedEntitlement>;
  translate: (env: Env, query: string) => Promise<string>;
  now: () => number;
}

const MAX_BODY_BYTES = 16_384;

class HttpError extends Error {
  constructor(
    readonly status: number,
    readonly code: string,
  ) {
    super(code);
  }
}

const invalidRequest = () => new HttpError(400, "invalid_request");

function json(status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json",
      "Cache-Control": "no-store",
    },
  });
}

export async function handleRequest(
  request: Request,
  env: Env,
  deps: Deps,
): Promise<Response> {
  try {
    const { query, jws } = await parseBody(request);
    await verifyEntitlement(env, deps, jws);
    const characters = await deps.translate(env, query);
    return json(200, { characters });
  } catch (error) {
    if (error instanceof HttpError) {
      return json(error.status, { error: error.code });
    }
    console.log("translate_proxy_unexpected_error");
    return json(502, { error: "translation_unavailable" });
  }
}

async function parseBody(
  request: Request,
): Promise<{ query: string; jws: string }> {
  if (request.method !== "POST") throw invalidRequest();
  const contentType = request.headers.get("Content-Type") ?? "";
  if (!contentType.toLowerCase().includes("application/json")) {
    throw invalidRequest();
  }
  const raw = await request.arrayBuffer();
  if (raw.byteLength > MAX_BODY_BYTES) throw invalidRequest();

  let parsed: unknown;
  try {
    parsed = JSON.parse(new TextDecoder().decode(raw));
  } catch {
    throw invalidRequest();
  }
  if (typeof parsed !== "object" || parsed === null) throw invalidRequest();
  const { q, jws } = parsed as { q?: unknown; jws?: unknown };
  if (typeof q !== "string" || typeof jws !== "string" || jws.length === 0) {
    throw invalidRequest();
  }
  const query = q.trim();
  const codePoints = [...query].length;
  if (codePoints < 1 || codePoints > 60) throw invalidRequest();
  return { query, jws };
}

async function verifyEntitlement(
  env: Env,
  deps: Deps,
  jws: string,
): Promise<void> {
  let decoded: DecodedEntitlement;
  try {
    decoded = await deps.verifyTransaction(env, jws);
  } catch (error) {
    if (error instanceof TransactionVerificationError) {
      console.log(`translate_proxy_verify_failed status=${error.status}`);
      throw new HttpError(401, "invalid_transaction");
    }
    throw error;
  }
  // Entitlement facts come from the decoded payload only, never the client.
  if (decoded.productId !== env.PRODUCT_ID) {
    throw new HttpError(403, "not_entitled");
  }
  if (decoded.expiresDate === undefined || decoded.expiresDate <= deps.now()) {
    throw new HttpError(403, "not_entitled");
  }
  if (decoded.revocationDate !== undefined) {
    throw new HttpError(403, "not_entitled");
  }
}

// --- Real dependencies ---

// Production first, then sandbox, so TestFlight/sandbox purchases work
// against the same endpoint (tech-plan "Proxy transaction validation").
async function verifyWithApple(
  env: Env,
  jws: string,
): Promise<DecodedEntitlement> {
  const { Environment, SignedDataVerifier, VerificationException } = await apple();
  const certs = [Buffer.from(rootG2), Buffer.from(rootG3)];
  // Online checks are OFF: the library's OCSP revocation call (jsrsasign)
  // dies in the Workers runtime and every real JWS came back status=2
  // (RETRYABLE_VERIFICATION_FAILURE, found live 2026-08-06). Offline mode
  // still verifies the full signature chain against the pinned Apple roots;
  // it skips per-request revocation and dates the check from signedDate.
  const production = new SignedDataVerifier(
    certs,
    false,
    Environment.PRODUCTION,
    env.BUNDLE_ID,
    Number(env.APP_APPLE_ID),
  );
  try {
    return await production.verifyAndDecodeTransaction(jws);
  } catch (error) {
    if (!(error instanceof VerificationException)) throw error;
    try {
      const sandbox = new SignedDataVerifier(
        certs,
        false,
        Environment.SANDBOX,
        env.BUNDLE_ID,
      );
      return await sandbox.verifyAndDecodeTransaction(jws);
    } catch (sandboxError) {
      if (sandboxError instanceof VerificationException) {
        throw new TransactionVerificationError(sandboxError.status);
      }
      throw sandboxError;
    }
  }
}

export async function callGoogle(env: Env, query: string): Promise<string> {
  let response: Response;
  try {
    response = await fetch(
      `https://translation.googleapis.com/language/translate/v2?key=${env.TRANSLATE_API_KEY}`,
      {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          q: query,
          source: "en",
          target: "yue",
          format: "text",
        }),
        signal: AbortSignal.timeout(3_000),
      },
    );
  } catch {
    console.log("translate_proxy_google_unreachable");
    throw new HttpError(502, "translation_unavailable");
  }

  let body: unknown;
  try {
    body = await response.json();
  } catch {
    body = undefined;
  }

  if (!response.ok) {
    const reason = (body as any)?.error?.errors?.[0]?.reason;
    console.log(`translate_proxy_google_status=${response.status}`);
    if (reason === "dailyLimitExceeded") {
      throw new HttpError(429, "quota_exceeded");
    }
    throw new HttpError(502, "translation_unavailable");
  }

  const text = (body as any)?.data?.translations?.[0]?.translatedText;
  const trimmed = typeof text === "string" ? text.trim() : "";
  if (trimmed.length === 0) {
    console.log("translate_proxy_google_empty");
    throw new HttpError(502, "translation_unavailable");
  }
  return trimmed;
}

const realDeps: Deps = {
  verifyTransaction: verifyWithApple,
  translate: callGoogle,
  now: () => Date.now(),
};

export default {
  fetch(request: Request, env: Env): Promise<Response> {
    return handleRequest(request, env, realDeps);
  },
};
