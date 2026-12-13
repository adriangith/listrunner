# Add a website product to the current store list

## Agreed interaction

The expanded shopping overlay exposes an **Add item to your list** control at
either end of the card rail. Cards cover the controls while browsing the middle
of the rail; each control fades with the square of its uncovered fraction as cards
cover it (half uncovered means 25% opacity, rather than the earlier 50%),
without a delayed opacity animation or a tappable area over the cards.
Paint the full-width labels behind the card rail, with no rectangular label clip
or cover panel. The actual rounded card must be what covers the label. Measure
exposure from the first/last card body, not the spacer that ends 12 points before
it. Separate transparent tap/accessibility targets sit above the rail only in the
uncovered region (minimum 44 points); visible labels are noninteractive and hidden
from accessibility. Fully covered controls have no actionable subtree.
Both end labels have 24 points of top padding, weighting the icon/text lower in
their slots while keeping the slot bottom clear of the Back/Skip navigation row.
The action is also available without horizontal scrolling through
an accessibility action and the collapsed bar. Existing card selection, collapse,
Back/Skip/Undo and retailer cart behavior remain unchanged.

With exactly one card, show only one end Add control at a time. Initially expose
left/start. An intentional rightward drag exposes left/start; a leftward drag
exposes right/end. Remember that side for the shopping view, including after
Cancel or collapse/expand. Use a pull-to-refresh-like resisted pull, not an enum
switch as soon as a threshold is crossed. After an 8-point dead zone, fade the old
side down continuously, pass through zero at 36 points and progressively reveal
the other side up to 64 points. Release at 64 or more predominantly horizontal
points (horizontal > 1.25 × vertical) to keep the new side; shorter pulls spring
back to the previous side. The card uses elastic displacement
`84 × translation / (abs(translation) + 84)`, with increasing resistance rather
than a hard clamp, then settles centrally without selecting/reordering/searching.
Card displacement still follows the finger directly, but the signed Add reveal
retargets a 0.22-second smooth catch-up animation (0.12-second ease-out for Reduce
Motion). This leaves visible follow-through after a fast flick rather than
traversing the whole fade in one input frame. The 36/64-point values are reveal
targets, not an instruction to skip intermediate rendered frames.
Both label and hit layers interpolate the same signed fade-through-zero value,
including during spring settling; never paint two sides simultaneously. A fading
side has an actionable subtree only once at least half visible and 44 points wide.
Reduce Motion omits card displacement and uses a short non-bouncy fade on release.
Hidden-side labels and buttons have no subtree. Bounded
Collapse-control accessibility actions can reveal either side without a drag.
Two or more cards retain the existing native-scrolling/two-end layout; adding a
second distinct product automatically returns to that layout. Returning from
multiple cards to one starts at left/start again. Duplicate merging that leaves
one card keeps the last revealed side.

Card status, name-selection and collapse buttons use a shared primitive button
style with contact-local tap recognition instead of the default permissive press.
The platform tap recognizer rejects movement beyond its tap tolerance, including
when the contact returns to its origin. Do not persist a custom cancellation
latch or gate button activation on the parent panel's touch/scroll state: native
pan arbitration can interrupt parent callbacks and leave a stale cancelled flag
that rejects later genuine taps. Recognized taps trigger directly without an
added cooldown, and explicit accessible activation remains available.
Buttons yield to the rail's native pan. Do not attach zero-distance drags inside
card button styles: even a
`simultaneousGesture` there can claim the active card's surface before ScrollView
starts scrolling. Dragging from any part of a card must remain available to the
multi-card rail without changing item status; background card taps also use
contact-local tap recognition.

For multiple cards, a passive UIKit anchor inside the rail content disables
`delaysContentTouches` on that enclosing UIScrollView only. A non-cancelling,
non-delaying touch-down observer stops remaining deceleration/animated scrolling
at the presented offset, then fails immediately so the same contact continues
to the normal tap/pan recognizers. It never performs a card action or changes
selection on touch-down. Remove the observer and restore the prior touch-delay
setting on detach or return to a single card. Do not change the retailer web
view's scroll policy or replace ScrollView's delegate/pan recognizer.

The left/leading control captures **Start of list**; the right/trailing control
captures **End of list**. Preserve that choice through grid selection, direct
detail reads, manual/assistive fallback, review and save retries. The native review
shows its Position and the controls announce their destination edge. The collapsed
shortcut and generic accessibility action retain the existing add-to-start default.
An existing matching item still merges/reactivates, but moves to the chosen edge
without creating a duplicate. Untouched items retain their relative order. The
position applies to the browsed store's list/card queue in either list scope;
All items grouping/category recency rules are otherwise unchanged. Typed input
and imports retain their existing ordering defaults.

After a successful save, reveal the saved product as the middle card without
making it active. Use the persisted UUID returned by saving (including a merged
row), not a name match or guessed index. Keep the active item, selection history,
website search/cart attribution and shopping controls unchanged. A collapsed
shortcut expands back to the cards to show the result. Cancelled or failed saves
do not reveal a new product. Explicitly selecting/tapping a card resumes normal
centring; tapping the still-active card also recentres it without changing history.
Keep distinct edge padding for 160-point active and 145-point inactive cards so a
new card can be exactly centred even at the start/end. Do not reorder saved items
just to centre a card; left/start and right/end persistence still apply.

Entering highlighted-product selection hides the existing rail without destroying
its ScrollView. Cancel (including manual-review Cancel) reveals the same horizontal
offset, not the active-card centre, and preserves collapsed/expanded state. Clearing
an old saved-product reveal on entry must not issue a scroll. Only successful saves
reveal the saved card; cancelling after a previous reveal keeps the user's current
rail position. Active item, website page and list data remain unchanged.

On a recognised product page, read its explicit product heading. On a grid,
temporarily hide the cards and place ListRunner-owned selection shields over
recognised product tiles. Tapping a shield selects that product, never clicks or
replays the website link/Add button. A native Cancel/manual-entry bar stays visible.
Scrolling remains possible. Shields use document-plane absolute positioning,
outside retailer tile/link subtrees, so ordinary page scrolling moves products
and shields together without JavaScript chasing viewport coordinates. A separate
transparent fixed blocker prevents unrelated website taps. Coalesce mutation,
resize, image/font-load and nested-scroll geometry updates into animation frames;
do not poll positions on a timer. A single 60-second deadline still bounds the mode.
Reposition shields as the layout changes and re-read
the exact tile at selection time; reject ambiguous links/names and stale tiles.
For VoiceOver or Switch Control, grid selection falls back to the native manual
composer: assistive activation can target an underlying website element without
visual hit testing. Product-page reads still prefill the native review. Enabling
either assistive technology during grid selection cancels the shields safely.

Show a native review sheet with editable product name and quantity (default 1),
the destination store, Add and Cancel. Only Add saves a Pending ListRunner item.
Preserve the active card, page, history and website scroll position; only the card
rail reveals the successfully saved product. Reuse store-local
duplicate merging, save-before-side-effects and store-promotion behavior. Do not
split or ingredient-parse product names containing commas or quantities. Do not
persist website URLs, prices, account data or image data in the shopping schema
for in-app picks. (Browser-shared products are the exception since schema V7:
the sanitized link the person explicitly shared is stored so the exact page
can reopen — see `plan.md` → Browser share-sheet product import. Prices,
account data and image data are still never stored.)

## Data and safety

Schema 8 adds optional `productSelection` data, independent of cart capability:
`productURLPattern`, `grid {containerSelector, titleSelector, linkSelector}` and
`detail {containerSelector, titleSelector}`. Old schemas 2–7 remain readable;
automationSchemaVersion keeps its existing meaning. Definitions opt in only with
explicit selectors; absent or unusable selectors offer manual entry, not broad DOM
or metadata guesses. Profiles cover Bunnings AU, Coles and IKEA AU with public rendered
grid and detail selector evidence. Coles was enabled after a separate review on
15 November 2026: product-tile title links and the dedicated product-buy heading
were verified using the production selection script, without retailer clicks.
Coles sometimes returns an empty document; unavailable/ambiguous content still
falls back to manual entry. Woolworths returned Access Denied during read-only
inspection; do not guess its selectors.
IKEA AU was enabled after a separate review on 17 November 2026. Its grid reads
`.plp-price-module__information h3` inside `[data-testid='plp-product-card']`;
detail reads `.pipcom-price-module__information h1` inside the dedicated
`.pipf-price-package__price-module-wrapper`. Both headings include the product
family and description, without price/rating text. Product links must resolve to
one Australian eight-digit article identity, preserving leading zeroes; tiles
with multiple variant IDs are not selectable. The production script passed a
live Chromium grid-shield tap and direct detail read without retailer clicks or
navigation. This does not certify iOS WebKit or all catalogue layouts.
Other stores offer manual entry until individually reviewed. Live native
verification remains a release gate.

Read public rendered DOM only, in the existing isolated WebKit world, on the active
trusted main-frame store document. No retailer APIs, credentials, storage reads,
cart mutations, checkout actions or synthetic retailer clicks. Bound nodes, text,
time and configuration size. Abort on navigation (including same-document URL
changes), backgrounding, dismissal, verification/recovery or reset. Keep old async
results from affecting a newer request. Clear shields/listeners/timers on every
exit. Pause automatic card progression and cart attribution while choosing/reviewing.

## Implementation and validation plan

1. Extend and test the strict configuration contract and initial profiles.
2. Add bounded isolated-world product reading and temporary grid shields, with
   offline DOM tests for identity, scrolling/layout changes, cancellation and no
   website click-through.
3. Add rail-end controls, selection-mode chrome and the native review sheet.
4. Wire both store-list and All items shopping flows into safe local persistence.
5. Run offline regression checks, commit/push the isolated branch, then build/test
   that exact revision in a separate Mac worktree without touching another agent's
   checkout or simulator. Record any unverified native/live behavior honestly.

Design reference: `docs/openpencil-screen-audit.md`, Shopping Flow card dimensions,
material/card overlap and existing adaptive native controls; user-provided Bunnings
screenshots establish the new rail-end placement. No existing OpenPencil document
is modified as part of implementation.
