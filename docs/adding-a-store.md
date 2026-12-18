# Adding a store

This is the short operating guide for a new retailer destination. Start with the
smallest useful capability; registration is not evidence that automation works.

## Capability ladder

1. **Registration and manual shopping** — trusted HTTPS hosts, homepage, country,
   display name, permanent list/session IDs, disabled-by-default visibility and the
   shared manual controls.
2. **Search** — enable only after native WebKit checks show the requested query is
   reflected and results actually correspond to it. A search page loading or a few
   coincidentally matching products is not proof.
3. **Add detection** — only when a user-requested add can be correlated to the exact
   product and a stable retailer confirmation using an existing reviewed strategy.
4. **Retailer-cart Undo** — separate scope. Require an independently reviewed,
   reversible operation and full-cart preservation proof. Never infer it from
   detection or from another retailer's implementation.

If the store needs a new strategy, stop treating it as routine store onboarding:
propose and test the generic engine change independently. Keep capability flags off
until the required evidence is recorded in `packages/ios/VALIDATION.md`.

## Before implementation

- Confirm scope and authorization. Read-only search checks do not authorize sign-in,
  account/fulfilment changes or cart mutations. Ask explicitly before any live Add,
  Undo, location selection or other state-changing test.
- Check existing store JSON, native strategy implementations and prior validation
  for the closest analogue. Reuse a strategy only if its evidence requirements fit.
- Do a read-only route feasibility check early in the actual iOS WebKit environment.
  Record exact final HTTPS host, route, query reflection, matching product links and
  blockers (consent, location/verification walls, empty results). Stop early if the
  site cannot support the requested capability safely.
- Reserve a permanent store ID and list/session/diagnostic identities; never reuse
  or renumber an existing identity. Regional variants need an explicit reviewed
  brand relationship and isolated data identities.

## Implementation and proof

Generate a disabled, unregistered draft and a short evidence checklist (no network,
no native permissions changed, no existing files overwritten):

```bash
python3 -B packages/ios/tools/store-onboarding.py scaffold \
  --id exampleAU --name 'Example Store' --country AU \
  --host shop.example --homepage 'https://shop.example/au/' \
  --search 'https://shop.example/search?q={query}' \
  --output /tmp/opencode/exampleAU-draft
```

The output directory must not already exist. Repeat `--host` for additional exact
reviewed hosts. Keep this draft as the one input for registration and search probes.
Keep `STATUS.md` as the compact current evidence record; link to detailed logs rather
than copying their contents into agent context. Never include account/cart secrets.

### Generate registration, rather than editing multiple switches

By default the tool generates two independent random UUIDs **once into the patch**,
never at runtime. Keeping the reviewed values in source makes them permanent and
avoids concurrent branches choosing the same next numeric suffix. Existing IDs are
never changed. If a destination explicitly requires the old sequential convention,
use `--serial N` only after fetching and checking current task branches; current-source
collision checks cannot detect an unfetched branch reserving the same suffix.

```bash
python3 -B packages/ios/tools/store-onboarding.py register \
  --config /tmp/opencode/exampleAU-draft/exampleAU.json \
  --data-domain shop.example \
  --output /tmp/opencode/exampleAU-registration.patch
git apply --check /tmp/opencode/exampleAU-registration.patch
# Review the patch, including exact hosts, reset-data domain, IDs and branding.
git apply /tmp/opencode/exampleAU-registration.patch
```

This generates the native case, names, exact hosts, homepage, data domain, two stable
UUID mappings, data-only JSON and Xcode reference/build/resource/group wiring.
It does not infer regional grouping or modify existing code/capability ceilings.
All capabilities remain disabled; new destinations remain unavailable in current
search-verified-only discovery. A changed source/project layout fails closed instead
of guessing. Existing stores retain their permanent identities and permissions.

### Inspect early, before building new cart logic

Use `strategies` for a small inventory of configured strategies and enabled examples.
This is generated from the current JSON, not a separate catalogue to maintain.

```bash
python3 -B packages/ios/tools/store-onboarding.py strategies
python3 -B packages/ios/tools/store-onboarding.py probe-plan \
  --config /tmp/opencode/exampleAU-draft/exampleAU.json \
  --query tea --query bread --product-selector 'a[href*="/product/"]' \
  --output /tmp/opencode/exampleAU-search.json
```

Review selectors for product links, reflected query, Add controls and card containers
(`--query-selector`, `--add-selector`, `--container-selector`). The DOM inspector
returns bounded product paths/counts, query reflection, control structure, conservative
strategy hints and blocker categories, not whole pages, cookies, account fields or raw dialog text. It never
clicks, submits or reads storage. Invalid selectors fail the probe, not open it up.
The two unrelated queries need stable predominantly relevant results, query reflection
and less than 50% catalogue overlap; matching links in a fixed catalogue cannot pass.
This is a baseline search proof, not proof of all catalogue types or cart support.

On a dedicated Mac simulator (never use one owned by another task):

```bash
python3 -B packages/ios/tools/store-onboarding.py probe \
  --plan /tmp/opencode/exampleAU-search.json \
  --destination 'platform=iOS Simulator,id=YOUR-DEDICATED-SIMULATOR-UUID' \
  --allow-live-search
```

Live search is explicit, GET-navigation-only and uses fresh nonpersistent iOS WebKit
sessions. No consent choice, verification bypass, sign-in, fulfilment or cart actions
are performed. Blockers fail the check; they are not reasons to broaden trust or loop.
The `.xcresult` retains structured observations and Xcode's pass/fail outcome. A JSON
report automatically includes the native inspection attachment, revision, config/plan
hashes, elapsed time and actual test counts; zero/skipped tests or missing inspection
evidence cannot produce a pass. The runner prints only outcome and artifact
paths. It never promotes capability flags. Build output is cached outside the checkout,
isolated per worktree; `--derived-data /external/cache/path` can reuse a reviewed cache.

For a network-blocked native smoke test, generate a plan with `--fixture` and run
`probe ... --fixture` without `--allow-live-search`. Synthetic fixture mode cannot
fall back to real websites and is **not** live retailer certification.

#### Calibrated comparison for an already-verified platform family

The strict two-query differential probe (≥75% exact-term matching, no
blockers) is miscalibrated for broad grocery terms on some platforms:
departments such as pasta/bananas legitimately return mostly
semantically related products whose link text lacks the exact term, and
a consent dialog can render over otherwise working results. When a new
destination shares the platform of an already search-verified store,
calibrate against that control instead of lowering the bar unseen:

1. Run the identical query set (same terms, same selectors) against the
   verified control and the candidate, in fresh nonpersistent WebKit.
2. The candidate passes only if, per query, it routes to the candidate
   template, reflects the query, renders ≥3 products, and its top
   matching examples are on-topic by inspection (record examples); and
   its pooled exact-term matching rate across the set is within 0.05 of
   the control's pooled rate for the identical queries. A zero-product
   or unreflected query fails the candidate regardless of pooled rate.
3. Consent-only dialogs are a handling matter, not a store failure:
   the probe readiness check allows consent-only blockers (the person
   dismisses the dialog manually in the WebView; no automatic consent
   choice is made), and any future cart profile on the shared platform
   must handle consent the same manual way (cf. the `setupPrompt`
   wait pattern) rather than auto-clicking. Verification, location and
   other dialog blockers still fail readiness.
4. Record the control, queries, per-query counts/rates, pooled rates,
   blocker prevalence and examples in `VALIDATION.md`. A candidate that
   merely beats a weak control, or whose top examples are off-topic,
   does not pass.

Worked calibration (19 December 2026): Kroger control, 10 queries —
pooled 195/272 = 0.717, reflected 10/10, consent on 5/10. The six
Kroger banners pooled 0.675–0.741 with 10/10 reflected and on-topic top
examples, so their search was promoted under this rule; cart detection
was not claimed. H-E-B (different platform) was judged on the same
evidence standards without a same-platform control: 455/606 = 0.751
pooled, 10/10 reflected, strict pairs 1–2 passed, location dialogs on
4/10 recorded as manual handling (products rendered behind them).

### Run checks and promote capabilities independently

- Run `bash packages/ios/tests/run-store-onboarding-check.sh <store-id>` on macOS.
  It also runs on Linux: it validates the selected resource and runs existing offline
  registration/resource/strategy, inspection, tooling and cloud-contract tests. On macOS it
  runs the complete existing native offline suite. It prints short outcomes and
  saves logs plus a JSON report outside the checkout. Exit 0 means all offline checks
  passed; 1 means failure; 2 means usage error or macOS checks remain blocked. It
  does **not** perform live retailer verification or validate the complete native
  schema on Linux. It checks the selected native enum and Xcode resource graph.
  Shared regression checks are not exhaustive for every new store:
  add that store's specific contract and live proof.
- Run only the focused native live test for the requested capability. Keep read-only
  search proof separate from authorized cart tests. Record device/OS, revision,
  query/product evidence, outcome and blockers in `packages/ios/VALIDATION.md`.
- Enable each capability in both bundled configuration and native policy only after
  its own proof passes. Preserve manual fallback and fail-closed behavior.

## Useful precedents

- Registration is generated from the disabled draft, not copied from an enabled store.
- URL-template search example: `walmart.json` (a new destination still needs its own proof).
- Existing cart strategy examples: inspect the current `cart.strategy` values in
  `packages/ios/ListRunner/Resources/` and their corresponding native implementation
  and live-proof records. Similar-looking markup alone is not enough to reuse one.

## Completion report

Report: destination identity, changed files, enabled capabilities, offline checks,
live checks, evidence path/revision and anything still blocked. Use **registered**,
**search verified**, **detection verified** and **Undo verified** precisely; do not
call a registration automated support.
## Optional search-results positioning

Native store definitions may add `search.resultsSelector` and
`search.resultsTopOffset` alongside `strategy` and `template`:

```json
"search": {
  "strategy": "urlTemplate",
  "template": "https://shop.example/search?q={query}",
  "resultsSelector": "[data-testid=\"results-grid\"]",
  "resultsTopOffset": 120
}
```

This selector is illustrative, not a verified retailer selector. Choose the
results container or the first product card, **not** a broad `main` element that
also contains banners. Multiple matches use the first visible, nonempty target.
Selectors must be nonblank and at most 1,024 UTF-8 bytes. The optional offset is
0–500 CSS pixels, measured below the viewport top; without it the gap is 12px.
An offset requires a selector. Keep offsets large enough to clear sticky headers,
and verify them in the embedded iPhone browser. Missing/invalid CSS or absent,
hidden, empty or busy targets quietly leave the page alone.

These are additive optional fields for native schema versions 2–5; no new engine
or schema major is required. Older bundled definitions remain valid. The legacy
extension/core schema is separate and is not changed by these fields. Drafts
remain disabled; adding results targeting never grants search/cart capabilities.
Edit the optional fields into a draft, then run the ordinary onboarding checks.

Settings → Shopping → **Auto-scroll to results** is app-wide and enabled by
default. It persists across stores/relaunches and resets with Reset Local Data,
not diagnostics/session clearing. It applies once after a new app-requested item
search or explicit reload/retry, including a promoted preload. Ordinary
website navigation, Add/quantity changes and resuming an existing page do not arm
it. Exact search-URL matching intentionally skips redirects and changed queries.

The app waits for visible results with stable geometry for three 100ms intervals,
up to eight seconds after arming, then scrolls immediately without animation.
User touch, pointer, wheel, keyboard or scroll input cancels it—even if input
arrives before page loading finishes. Disabling the preference, navigating,
dismissing, switching stores, backgrounding or entering recovery also cancels.
Ready hidden preloads can position their results during the cooldown, using the
same stable-geometry checks and current preference. This is best effort: iOS can
delay hidden-page timers or layout. Promotion starts a fresh, bounded visible
check, correcting only if the desired position differs by more than one CSS
pixel. It also covers a grid that appeared after the background attempt timed
out. User input remains observed between preparation and promotion and prevents
any later correction. Background preparation never moves the current page.

Bundled targets use first-product selectors for Coles
(`[data-testid="product-tile"]`) and IKEA AU (`[data-testid='plp-product-card']`),
and the results grid for Woolworths
(`[data-testid="search-results-product-scrollable-content"]`), with a 120px
header gap. See `packages/ios/VALIDATION.md` for live versus fixture evidence;
selector reuse alone does not certify scrolling. All other definitions currently
omit the fields. In particular, Bunnings' broad cart
`main` selector is **not** suitable evidence for a results-grid target.

Woolworths' current results grid replaces the obsolete `wc-product-tile` target;
its search-scroll selector is deliberately independent of the legacy cart-tile
selector. Do not widen cart detection as part of a results-positioning change.
Page-generated scroll restoration is not user input: cancellation observes touch,
pointer, wheel, keyboard and native pan gestures rather than every DOM `scroll`
event. The isolated opt-in `testLiveWoolworthsResultsScroll` probe exercises the
real app search and scroll engine in iOS WebKit and reports only enum states,
booleans and geometry. Launch it through xcodebuild with
`TEST_RUNNER_LISTRUNNER_LIVE_RESULTS_SCROLL=1`; it does not interact with retailer
controls, consent, account, location or cart settings.

## Optional local-list product selection (native schema 8)

This is separate from search/cart automation. Schema 8 retains the schema-7 single
category and `automationSchemaVersion` and accepts an optional `productSelection`:

```json
"productSelection": {
  "productURLPattern": "_p(\\d{1,32})$",
  "grid": {
    "containerSelector": "[data-search-product-tile=\"true\"]",
    "titleSelector": "a[href*=\"_p\"] p",
    "linkSelector": "a[href*=\"_p\"]"
  },
  "detail": {
    "containerSelector": "main#main .container-main",
    "titleSelector": "h1[data-locator=\"product-title\"]"
  }
}
```

This is Bunnings AU's reviewed public DOM, not a template to copy blindly to
another store. Select one tile per product, one unique rendered name and one
trusted product-link identity (repeated links to the same ID are fine). Do not
use a whole results grid, price/rating text, cart badge, broad metadata or a
recommendation as the product title. The regex matches pathname only and requires
exactly one captured ID; selectors are bounded to 1024 UTF-8 bytes, regex to 512.
Both grid/detail rules are required. No additional keys or executable code are
accepted. Schemas 2–7 remain readable and cannot contain this field.

Verify temporary shields, scrolling/reflow, Cancel/navigation/background cleanup,
native review, local persistence/failure recovery and no retailer click-through
in embedded WebKit. The native review defaults quantity to 1 rather than reading
the retailer's purchase quantity. Missing/ambiguous profiles fall back to manual
entry. Adding this field never enables cart capabilities and never authorises a
retailer cart mutation. See `store-product-to-list.md` for the complete contract.

## Hardcoded-store audit (December 2026)

Every store-specific branch in the iOS app, injected JS and Python tools was
audited and classified: **(a)** data that moved into the store JSON / reusable
engine configuration, **(b)** legitimately store-specific and already
configuration-driven (including generated registration mirrors and test
fixtures), or **(c)** policy that must stay native because bundled JSON must
not be able to authorise it by itself. Rule of thumb: *values* belong in JSON;
*ceilings* (which strategy families a store may use at all) stay in reviewed
native code as a second key.

### (a) Moved to configuration — behaviour unchanged

| Hardcoding (before) | Now |
|---|---|
| Browsing-only auth hosts keyed by store in `allowsNavigation` (Coles, Sainsbury's, Waitrose, Kroger, Bunnings, Bunnings NZ) | Optional top-level `navigationHosts` per store JSON; generic exact-host check (still never automation-trusted) |
| IKEA AU path lock `/au/en/` in Swift `allows`, product-selection argument and snapshot JS | Optional top-level `requiredPathPrefix`; generic prefix + traversal rejection; snapshot path must sit under it |
| IKEA 8-digit and Waitrose 3-part product-ID shapes in Swift/JS | Optional cart `identityPattern` (anchored regex) |
| Woolworths 8000 ms legacy confirmation window (Swift timeout + JS) | Optional cart `confirmationWindowMS` (default 3000) |
| Bunnings/Kmart scoped-identity branch `config.id === 'bunnings' \|\| config.id === 'kmart'` | Optional cart `scopedProductIdentity: true` |
| `#pdp-footer-container` sticky selector literal | Optional cart `stickyContainerSelector` |
| Headings literal `'h1'` in scoped resolution | Optional cart `headingSelector` (generic `h1` default) |
| Woolworths-only ancestor tile fallback and Add-control-as-zero evidence | Optional cart `ancestorTileFallback` / `addControlAsZeroEvidence` |
| Quantity-stepper fallback selector and product-ID attribute list literals in the legacy engine | Optional cart `quantityFallbackSelector` / `identityAttributes` (set on every cart store) |
| `bunningsPageProductID` name in JS (already generic, pattern-driven) | Renamed `pageProductID` |
| Tesco login-replay auth/storefront paths, `/groceries/en-GB/` → `/shop/en-GB/` canonicalisation, `UpdateBasket`/`basket` Apollo names — in Swift and the page-world observer | Optional top-level `loginReplay` block in `tesco.json`, carried into the observer rule payload; gates now test for the block, not the store ID |
| IKEA snapshot-engine literals: article-number label regex, cart-badge selector/count/empty label, `data-product-number` attribute, draft-quantity label heuristic, 8-digit check, `config.id !== 'ikeaAU'` JS gate | `cart.snapshot` contract fields (`articleLabelPattern`, `badgeSelector`, `badgeCountPattern`, `badgeEmptyLabel`), profile `identityAttribute` / `draftQuantityLabelPattern`, cart `identityPattern`, top-level `requiredPathPrefix` |
| Dead `#if false` brand-discovery JS with `/logo\|coles\|woolworths/i` | Deleted (never compiled; its types no longer exist) |

### (b) Store-specific but already configuration-driven — no move

- The profiled/legacy/snapshot engines themselves: every selector, label
  pattern, receipt/acknowledgement/fulfilment/setup-prompt rule, identity
  strategy and confirmation window already comes from `cart` in each store
  JSON (`StoreDefinition` is serialised wholesale into `__listRunnerStoreConfig`).
- Results-scroll and product-selection scripts: selector/offset/hosts/path
  prefix already arrive as configuration/arguments.
- `StoreID` registration switches (`displayName`, `hosts`, `dataDomain`,
  `home`, `defaultCategory`, fallback `addedColor`, `listID`, `websiteDataID`):
  generated mirrors of the JSON draft by `store_registration.py`, and the
  fallback source when a bundled JSON is corrupt. Permanent list/website-data
  UUIDs must never become mutable JSON.
- Brand grouping (`brandID`/`brandName`/`regionalCountryCode`): registry
  identity, hand-reviewed per regional destination; the generator deliberately
  does not infer it.
- Python tools (`store-onboarding.py`, `store_registration.py`,
  `inspect-store.js`): already generic over caller-supplied config; the only
  store-named lists are test-file allowlists and frozen expected-set contracts
  in `tests/` (category/serial/capability pins), whose duplication of JSON is
  the regression test itself.
- DEBUG/UI-test fixtures keyed to representative stores (Bunnings product
  fixture, resume/idle-recovery samples, seeded data): test data, not
  production logic.

### (c) Must stay native — bundled JSON must not self-authorise

| Policy | Why it stays |
|---|---|
| Capability ceilings `permitsSearch` / `permitsCartDetection` / `permitsCartUndo` and the hidden-store projection | Cart-safety second key: a JSON edit alone cannot enable unreviewed search, detection or retailer-cart Undo |
| `verifiedCartSnapshot` restricted to IKEA AU (schema 5); snapshot path must sit under `requiredPathPrefix` | Separately reviewed replay engine; JSON cannot opt another retailer into holding/replaying Add taps |
| `capturedURLComponent` identity store allowlist; Priceline image-identity exact host; Walgreens-only acknowledgement `successPattern`/`fulfillment` | Reviewed schema-feature gates backing the generic JS |
| Product-ID length/charset bounds when no `identityPattern` is declared, quantity bounds, HTTPS/exact-host/port/no-credential checks, trusted-tap and single-match rules | Safety invariants of the engines, independent of retailer |
| Coles default (unnamed) website-data store; Coles extra session-reset domains (`ownsDataDomain`); legacy-install default stores and Coles backfills | One-off migration/session preservation: moving them risks orphaning existing sign-ins or silently changing old installs |
| Officeworks persistent live-cart probe gate | DEBUG-only experiment isolation; generalising it would widen persistent-store access |
| Closed `DiagnosticEntry.Host` enum | Privacy: unknown hosts are dropped from diagnostics rather than persisted |

New stores therefore still register as browsing-only and gain behaviour only
by declaring values in JSON plus any native ceiling change a human reviews —
exactly the capability ladder at the top of this guide.
