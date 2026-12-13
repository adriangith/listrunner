// Read-only DOM inspection. This function never clicks, submits, fetches, reads
// cookies/storage, or returns page HTML/account fields. Used by native XCTest.
options => {
  const visible = element => {
    if (!element || !element.getClientRects().length) return false;
    const style = getComputedStyle(element);
    return style.display !== 'none' && style.visibility !== 'hidden' && Number(style.opacity) !== 0;
  };
  const query = options.query.toLocaleLowerCase().trim();
  const terms = query.split(/\s+/).filter(Boolean);
  const matches = text => terms.every(term => text.toLocaleLowerCase().includes(term));
  const pick = selector => [...document.querySelectorAll(selector)].filter(visible);
  // Optional reviewed product-identity rule from the store's own profile
  // (plan-supplied, one capture group). When present, links are counted by
  // captured identity so ref-variant duplicate links to the same product do
  // not inflate the denominator; paths the pattern does not recognise keep
  // their full pathname and are never merged or dropped. Absent pattern =
  // pathname counting, unchanged for every other store.
  let identityRE = null;
  if (options.identityPattern) {
    try { identityRE = new RegExp(options.identityPattern); } catch { identityRE = null; }
  }
  const all = pick(options.productSelector);
  // Do not silently truncate a catalogue and then claim a relevance percentage.
  const overflow = all.length > 500;
  const products = new Map();
  for (const link of all.slice(0, 500)) {
    const name = (link.textContent || link.getAttribute('aria-label') || '').trim();
    const raw = link.getAttribute('href');
    if (!raw || !name) continue;
    const url = new URL(raw, location.href);
    if (url.protocol !== 'https:' || url.origin !== location.origin || url.username || url.password) continue;
    const path = url.pathname; // never return tracking queries or fragments
    const key = identityRE ? (path.match(identityRE)?.[1] ?? path) : path;
    products.set(key, (products.get(key) || false) || matches(name));
  }
  const paths = [...products.keys()].sort();
  const matching = [...products].filter(([, match]) => match).map(([path]) => path).sort();
  const quantityContainers = new Set();
  for (const link of all.slice(0, 500)) {
    const container = link.closest?.(options.containerSelector);
    if (container && [...container.querySelectorAll('input[type="number"],[role="spinbutton"]')].some(visible)) {
      quantityContainers.add(container);
    }
  }
  const numericPathCandidates = paths.filter(path => /(?:[-/])\d{1,32}\/?$/.test(path)).length;
  const reflected = pick(options.querySelector).some(element => matches(element.value || element.textContent || ''));
  // Verification-only diagnostic (plan opt-in; never affects the verdict
  // above): bounded text of the reflection candidate elements themselves —
  // the plan's query selector, headings, and the storefront search fields —
  // so a reflection miss can be attributed (singularised/corrected query,
  // split heading text, hidden/absent heading, empty search field) from
  // evidence instead of speculation. Text is whitespace-normalised and
  // capped; no other form fields, attributes, storage or page content are
  // read, and at most 12 entries are returned.
  let reflectionEvidence = [];
  let reflectionEvidenceCounts = {};
  if (options.diagnosticReflection) {
    const seen = new Set();
    for (const selector of [options.querySelector, 'h1', 'input[name="field-keywords"]', 'input[name="q"]', 'input#twotabsearchtextbox']) {
      if (!selector) continue;
      const found = [...document.querySelectorAll(selector)];
      reflectionEvidenceCounts[selector] = found.length;
      for (const element of found.slice(0, 6)) {
        const fullText = element.value || element.textContent || '';
        const entry = {
          tag: element.tagName.toLowerCase(),
          id: String(element.id || '').slice(0, 60),
          className: typeof element.className === 'string' ? element.className.slice(0, 80) : '',
          visible: visible(element),
          // Per-term presence on the FULL text (booleans only), so a capped
          // excerpt cannot hide whether a later query term appears at all.
          termHits: terms.map(term => fullText.toLowerCase().includes(term)),
          text: fullText.replace(/\s+/g, ' ').trim().slice(0, 160),
        };
        const key = entry.tag + '|' + entry.id + '|' + entry.text;
        if (seen.has(key)) continue;
        seen.add(key);
        reflectionEvidence.push(entry);
        if (reflectionEvidence.length >= 12) break;
      }
      if (reflectionEvidence.length >= 12) break;
    }
  }
  const controls = pick(options.addSelector).slice(0, 40).map(element => ({
    tag: element.tagName.toLowerCase(), disabled: Boolean(element.disabled),
    hasProductContainer: Boolean(element.closest(options.containerSelector))
  }));
  const blockers = pick('[role="dialog"],[aria-modal="true"]').slice(0, 10).map(element => {
    const text = (element.textContent || '').toLocaleLowerCase();
    if (/cookie|consent/.test(text)) return 'consent';
    if (/captcha|verify|verification|robot/.test(text)) return 'verification';
    if (/postcode|zip code|location|delivery/.test(text)) return 'location';
    return 'dialog';
  });
  return {origin: location.origin, path: location.pathname, queryReflected: reflected,
    productCount: paths.length, matchingCount: matching.length, paths, matching, reflectionEvidence,
    reflectionEvidenceCounts,
    overflow, controls, blockers,
    strategyHints: {
      numericPathCandidates, quantityContainers: quantityContainers.size,
      candidate: numericPathCandidates && quantityContainers.size ? 'review-profiled-quantityIncrease' : 'requires-review',
      warning: 'Markup hints only; no product identity, applied quantity, Add detection or Undo is certified'
    },
    strategyFit: 'requires-review', cartVerification: 'not-performed'};
}
