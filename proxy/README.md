# jyutkeep-translate proxy

Stateless Cloudflare Worker behind the Pick for subscribers (ADR 0019). One
endpoint, `POST /translate`: verify the Apple subscription JWS with Apple's
`@apple/app-store-server-library`, forward the word to Google Translate
(en → yue), return `{"characters": "..."}`. It stores nothing — no accounts,
no KV, no logs beyond status classes.

The full request/response contract lives in the tech plan
(`claude-docs/canto/active/premium-pick-lookup-redesign/premium-pick-lookup-redesign-tech-plan.md`,
"API Endpoint"). Short form: 400 `invalid_request`, 401 `invalid_transaction`,
403 `not_entitled`, 429 `quota_exceeded`, 502 `translation_unavailable`.

## Runtime gate status

**NOT PASSED YET.** Local tests and the dry-run bundle pass (2026-08-06), but
the Worker is only accepted once a deployed instance verifies a **real
sandbox purchase JWS** end-to-end (tech plan "Runtime gate and kill
criteria"). If that gate fails, fall back to Cloud Run per the plan — do not
hand-roll verification to rescue Workers.

Deployed URL: _record here after the gate passes, then paste into
`OnlineTranslator.proxyURL`._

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

Non-secret vars (`BUNDLE_ID`, `PRODUCT_ID`, `APP_APPLE_ID`) live in
`wrangler.jsonc`. `APP_APPLE_ID` 6792898946 is the numeric App Store id of
the JyutKeep app record.

## Google quota (the real cost backstop)

Before the route goes public, set the Cloud Translation quota to **20,000
characters/project/day** in Google Cloud Console (IAM & Admin → Quotas →
Cloud Translation API → v2 characters per day) and capture a screenshot as
evidence in the release checklist. Quotas reset midnight Pacific; changes can
take 24 h. The Worker maps Google's `dailyLimitExceeded` to 429 so the app
shows "Pick unavailable today" instead of an error.

## Apple root certificates

`certs/AppleRootCA-G2.cer` and `certs/AppleRootCA-G3.cer` are committed,
DER-encoded, downloaded 2026-08-06 from Apple PKI:

- <https://www.apple.com/certificateauthority/AppleRootCA-G2.cer>
- <https://www.apple.com/certificateauthority/AppleRootCA-G3.cer>

Verified at download (`openssl x509 -noout -subject -enddate`): both
`CN=Apple Root CA - G2/G3, O=Apple Inc.`, expiring 2039-04-30.

## Key rotation

If the Google key ever leaks: rotate it in Google Cloud Console, then
`npx wrangler secret put TRANSLATE_API_KEY` with the new value. The app keeps
working offline while the secret changes.
