---
name: sim-harness
description: Write or debug Maestro flows for the harness/sim simulator tests - launch args, the fake translate proxy, battle tap ids and timing traps. Use when adding a harness/flows/*.yaml or poking the app on the simulator by hand.
---

# Simulator harness details

For one-off
poking: `harness/sim proxy start`, `launch [--free] [--onboarding] [--seed]`,
`tree`, `tap "<label>"`, `type`, `shot`, `logs`. Run `harness/sim` alone for the full list.

- The Pick never leaves the Mac. `harness/fake-proxy.mjs` (port 3796) stands in for
  `proxy/`, with the same status codes. `zzquota`, `zzdown`, `zzforbidden` and `zzhang`
  force each failure. Add words to its `WORDS` table as flows need them.
- Debug-only launch args in `Canto/Models/HarnessOverrides.swift`: `-harnessProxy`
  (loopback only), `-harnessPremium entitled|none`, which skips StoreKit, and
  `-harnessQuickClimb YES`, which gives every floor of a new climb 1 HP.
  `-hasOnboarded YES|NO` is plain `@AppStorage`. In Maestro YAML, quote it (`"YES"`);
  a bare `true` is not read.
- New flow: add `harness/flows/<name>.yaml` with `clearState: true` and a
  `takeScreenshot: smoke-<name>`. Tap the search field by `id: "lookup.query"`
  (the placeholder isn't in the tree). Battle taps use `battle.hand.card` and
  `battle.card.face`. The hand stays in the tree under an open card, so gate
  the hand tap on `notVisible: "Hit"`. Never use `waitForAnimationToEnd` in a
  battle: the screen never stops animating, so each wait runs to its timeout.
