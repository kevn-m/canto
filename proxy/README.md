# jyutkeep-translate proxy

Cloudflare Worker behind the Pick for subscribers (ADR 0019). One
endpoint, `POST /translate`: verify the Apple subscription JWS with Apple's
`@apple/app-store-server-library`, forward the word to Google Translate
(en → yue), return `{"characters": "..."}`. No accounts, and no logs beyond
status classes. It stores two things:

- a daily character count under a hashed subscriber id, erased at midnight UTC
  (ADR 0040)
- single words, with no link to who looked them up (ADR 0041): Google's answer
  for 30 days, and a monthly lookup count for about a year

The full request/response contract lives in the tech plan
(`claude-docs/canto/active/premium-pick-lookup-redesign/premium-pick-lookup-redesign-tech-plan.md`,
"API Endpoint"). Short form: 400 `invalid_request`, 401 `invalid_transaction`,
403 `not_entitled`, 429 `quota_exceeded`, 502 `translation_unavailable`,
503 `rate_limited`.

## Usage limits

| Limit | Value | Where | App shows |
|---|---|---|---|
| Per subscriber, per minute | 30 lookups | `BURST_LIMITER` in `wrangler.jsonc` | Pick unavailable, with Retry |
| Per subscriber, per UTC day | 5,000 characters | `src/index.ts` | Pick unavailable today |
| All sandbox purchases, per UTC day | 4,000 characters | `src/index.ts` | Pick unavailable today |
| Everyone, per Pacific day | 50,000 characters | Google Cloud quota | Pick unavailable today |

The per-minute limit is approximate and counts per Cloudflare location. The
daily limits are exact. If a limiter breaks, the Worker logs
`translate_proxy_limiter_error` and lets the lookup through; Google's quota
still caps the bill.

A failed Google call still counts towards the day. A word answered from the
database doesn't.

## Popular words

Only subscribers' lookups reach the Worker, and only single words are counted.
`sandbox = 1` is TestFlight and App Review.

```bash
npx wrangler d1 execute jyutkeep-words --remote --command \
  "SELECT word, SUM(lookups) AS total FROM word_counts WHERE sandbox = 0 GROUP BY word ORDER BY total DESC LIMIT 50"
```

First-time setup, before the deploy. `create` prints a `database_id`; add it to
`d1_databases` in `wrangler.jsonc`:

```bash
npx wrangler d1 create jyutkeep-words
npx wrangler d1 migrations apply jyutkeep-words --remote
```

A daily job deletes expired rows. If the database is down, lookups go straight
to Google and the Worker logs `translate_proxy_words_error`.

## Runtime gate status

**DEPLOYED 2026-08-06; sandbox-JWS proof still pending.** Live at
`https://jyutkeep-translate.south-kay.workers.dev` (account
south.kay@gmail.com — confirm this is the right Cloudflare account before
the URL goes into the app). Gate progress:

- [x] Local tests (25) + typecheck + bundle
- [x] `wrangler deploy` with `nodejs_compat` — needed one fix: Apple's
  library (via jsrsasign) makes random values at module load, which Workers
  forbids in global scope, so `src/index.ts` imports it lazily inside the
  first request
- [x] Live contract smoke: GET/bad JSON/overlong → 400, tampered JWS → 401
  (Apple's verifier ran in Workers — the Cloud Run fallback is not needed)
- [x] Real sandbox purchase JWS verified end-to-end 2026-08-06: Kevin's
  TestFlight trial purchase → Worker → Apple verifier → Google → gold Pick
  on device. **GATE PASSED — Workers is the accepted runtime.** One
  deviation from the tech plan: `enableOnlineChecks` is false, because the
  library's OCSP call (jsrsasign) fails in Workers (every real JWS returned
  status=2). Offline mode keeps the full pinned-root signature chain; it
  skips per-request revocation of Apple's chain — accepted risk.
- [x] Google quota capped at 20,000 chars/day 2026-08-06 (evidence:
  `claude-docs/canto/active/premium-pick-lookup-redesign/references/google-quota-cap-20000-2026-08-06.png`)
- Accepted risk (2026-08-11 hardened review): `verifyWithApple` falls back to
  the SANDBOX environment, so a free sandbox purchase yields a JWS the live
  Worker accepts — a paywall bypass in principle. Kept deliberately: App
  Review's own IAP tests run as sandbox purchases against the production app,
  so rejecting sandbox breaks review. Blast radius is bounded by the 20k/day
  quota (~$0.40/day worst case); the burn-everyone's-quota DoS is real but
  needs a motivated attacker for a niche kids app. **Closed by ADR 0040:**
  sandbox purchases now share their own 4,000 characters a day.

## Commands

```bash
npm ci                 # install (lockfile pins @apple/app-store-server-library 3.1.0)
npm test               # vitest: full contract + adversarial suite
npx tsc --noEmit       # typecheck
npx wrangler deploy --dry-run --outdir /tmp/wrangler-dry   # bundle without deploying

npx wrangler secret put TRANSLATE_API_KEY   # the Google key (same value as Canto/Resources/secrets.json)
npx wrangler deploy    # needs a Cloudflare login or CLOUDFLARE_API_TOKEN

npx wrangler deployments list               # rollback: find the previous id…
npx wrangler rollback [deployment-id]       # …and restore it (or disable the route in the dashboard)
```

Wrangler can't roll back past the version that first added `DailyUsage` (a
Durable Object migration). To undo the limits, remove the `enforceLimits` call
and deploy again.

Non-secret vars (`BUNDLE_ID`, `PRODUCT_ID`, `APP_APPLE_ID`) live in
`wrangler.jsonc`. `APP_APPLE_ID` 6792898946 is the numeric App Store id of
the JyutKeep app record.

## Google quota (the real cost backstop)

Before the route goes public, set the Cloud Translation quota to **50,000
characters/project/day** (it was 20,000 until ADR 0040) in Google Cloud Console (IAM & Admin → Quotas →
Cloud Translation API → v2 characters per day) and capture a screenshot as
evidence in the release checklist. Quotas reset midnight Pacific; changes can
take 24 h. The Worker maps Google's `dailyLimitExceeded` to 429 so the app
shows "Pick unavailable today" instead of an error.

Two more console steps:

- **Alert at 50%.** On the same Quotas page, select the v2 characters-per-day
  row, create a usage alert, and set it to 50%. An alert means raise the cap
  (more subscribers) or look for abuse.
- **Restrict the key.** APIs & Services → Credentials → the Translate key → API
  restrictions → Cloud Translation API only. Don't add an IP restriction,
  because Workers have no fixed outgoing address.

At about 100 characters per subscriber per day, 50,000 covers roughly 500
subscribers.

`translate_proxy_subscriber_daily_limit` in the Worker logs (dashboard, kept up to 7 days) means someone used
their 5,000. If real people hit it, raise `SUBSCRIBER_DAILY_CHARACTERS`.

## Apple root certificates

`certs/AppleRootCA-G2.cer` and `certs/AppleRootCA-G3.cer` are committed,
DER-encoded, downloaded 2026-08-06 from Apple PKI:

- <https://www.apple.com/certificateauthority/AppleRootCA-G2.cer>
- <https://www.apple.com/certificateauthority/AppleRootCA-G3.cer>

Verified at download (`openssl x509 -noout -subject -enddate`): both
`CN=Apple Root CA - G2/G3, O=Apple Inc.`, expiring 2039-04-30.

## Key rotation

If the Google key ever leaks:

1. Create a second key in Google Cloud Console, restricted to the Cloud
   Translation API.
2. `npx wrangler secret put TRANSLATE_API_KEY` with the new value.
3. Look up a word on a subscribed phone and confirm the Pick appears.
4. Delete the old key, and update `Canto/Resources/secrets.json`.

If the old key is being abused, delete it first. The Pick stops until step 2,
and offline results keep working. Rotating restarts the day's usage counts,
because the subscriber hash uses this key.
