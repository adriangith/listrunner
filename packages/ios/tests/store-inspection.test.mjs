import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import test from 'node:test';

const source = readFileSync(new URL('../tools/inspect-store.js', import.meta.url), 'utf8');
function inspect({ links = [], reflected = 'milk', dialogs = [], controls = [], query = 'milk', identityPattern = null,
                     headings = [], headings2 = [], roleHeadings = [], searchInputs = [], diagnosticReflection = false } = {}) {
  const node = (text, href, visible = true, attrs = {}) => ({
    textContent: text, getClientRects: () => visible ? [{}] : [],
    getAttribute: key => key === 'href' ? href : null,
    tagName: attrs.tagName || 'BUTTON', value: attrs.value || '', id: attrs.id || '',
    className: attrs.className || '', closest: () => null
  });
  const context = vm.createContext({ URL, location: new URL('https://shop.example/search?q=milk'),
    getComputedStyle: () => ({ display: 'block', visibility: 'visible', opacity: '1' }),
    document: { querySelectorAll(selector) {
      if (selector === 'products') return links.map(([text, href, visible]) => node(text, href, visible));
      if (selector === 'query') return [node(reflected)];
      if (selector === 'adds') return controls.map(text => node(text));
      if (selector === 'h1') return headings.map(h => node(h.text, null, h.visible !== false,
        { tagName: 'H1', id: h.id, className: h.className, value: h.value }));
      if (selector === 'h2') return headings2.map(h => node(h.text, null, h.visible !== false,
        { tagName: 'H2', id: h.id, className: h.className, value: h.value }));
      if (selector === '[role="heading"]') return roleHeadings.map(h => node(h.text, null, h.visible !== false,
        { tagName: h.tagName, id: h.id, className: h.className, value: h.value }));
      if (selector.startsWith('input')) return searchInputs.map(s => node(s.text || '', null, s.visible !== false,
        { tagName: 'INPUT', id: s.id, className: s.className, value: s.value }));
      return dialogs.map(text => node(text));
    } }
  });
  return JSON.parse(JSON.stringify(vm.runInContext(`(${source})`, context)({
    query, productSelector: 'products', querySelector: 'query',
    addSelector: 'adds', containerSelector: 'cards', identityPattern, diagnosticReflection
  })));
}
test('inspection finds distinct product identities, matching query and blocker categories without raw text', () => {
  const result = inspect({ links: [['Fresh milk', '/p/1?tracking=secret'], ['Milk', '/p/1'], ['Bread', '/p/2']],
    dialogs: ['Cookie consent personal secret'], controls: ['Add private product'] });
  assert.equal(result.productCount, 2);
  assert.equal(result.matchingCount, 1);
  assert.equal(result.queryReflected, true);
  assert.deepEqual(result.blockers, ['consent']);
  assert.equal(result.controls.length, 1);
  assert.equal(JSON.stringify(result).includes('secret'), false);
  assert.equal(JSON.stringify(result).includes('private'), false);
});
test('inspection rejects hidden, foreign, insecure, credentialled and unnamed products', () => {
  const result = inspect({ reflected: 'All products', links: [
    ['Milk', '/p/hidden', false], ['Milk', 'https://evil.example/p/1'],
    ['Milk', 'http://shop.example/p/1'], ['Milk', 'https://user@shop.example/p/1'], ['', '/p/empty']
  ] });
  assert.equal(result.productCount, 0);
  assert.equal(result.queryReflected, false);
});
test('inspection reports overflow rather than certifying a truncated catalogue', () => {
  const result = inspect({ links: Array.from({ length: 501 }, (_, i) => ['Milk', `/p/${i}`]) });
  assert.equal(result.overflow, true);
  assert.equal(result.productCount, 500);
});
// Scoped identity rule (Amazon AU profile pattern): ref-variant duplicate
// links to one ASIN count as one product; distinct ASINs count separately;
// paths the pattern does not recognise keep their full pathname.
const ASIN_PATTERN = '(?:/dp/|/gp/product/)([A-Z0-9]{10})(?:/|$)';
test('identity pattern deduplicates ref-variant links of the same ASIN without filtering nonmatches', () => {
  const result = inspect({ query: 'coffee beans', identityPattern: ASIN_PATTERN, links: [
    ['Coffee Beans 1kg', '/Lavazza/dp/B012345678/ref=mp_s_a_1_1'],
    ['Pack', '/Lavazza/dp/B012345678/ref=pv_2d_sr_B012345678'],
    ['Coffee Beans Decaf', '/Grinders/dp/B087654321/ref=mp_s_a_1_2'],
    ['Coffee Beans Decaf', '/Grinders/dp/B087654321/ref=pv_2d_sr_B087654321'],
    ['Dog Food Lamb', '/BlackHawk/dp/B099999999/ref=mp_s_a_1_3'],
    ['Coffee Beans Yard', '/Other/dp/B077777777'],
    ['Mystery', '/other/B012345678'],
  ] });
  // 4 ASINs + 1 unrecognised path kept verbatim; nothing merged or dropped.
  assert.equal(result.productCount, 5);
  assert.equal(result.matchingCount, 3);
  assert.deepEqual(result.paths, ['/other/B012345678', 'B012345678', 'B077777777', 'B087654321', 'B099999999']);
  assert.deepEqual(result.matching, ['B012345678', 'B077777777', 'B087654321']);
});
test('identity pattern keeps an unrelated query matching nothing (negative control)', () => {
  const result = inspect({ query: 'coffee beans', identityPattern: ASIN_PATTERN, links: [
    ['Dog Food Lamb', '/BlackHawk/dp/B099999999/ref=mp_s_a_1_1'],
    ['Dog Food Lamb', '/BlackHawk/dp/B099999999/ref=pv_2d_sr_B099999999'],
    ['Pet Bowl', '/gp/product/B088888888'],
  ] });
  assert.equal(result.productCount, 2);
  assert.equal(result.matchingCount, 0);
});
test('identity-scoped catalogues for unrelated queries stay disjoint', () => {
  const coffee = inspect({ query: 'coffee beans', identityPattern: ASIN_PATTERN, reflected: 'coffee beans', links: [
    ['Coffee Beans 1kg', '/Lavazza/dp/B012345678/ref=mp_s_a_1_1'],
    ['Coffee Beans 1kg', '/Lavazza/dp/B012345678/ref=pv_2d_sr_B012345678'],
  ] });
  const dogs = inspect({ query: 'dog food', identityPattern: ASIN_PATTERN, reflected: 'dog food', links: [
    ['Dog Food Lamb', '/BlackHawk/dp/B099999999/ref=mp_s_a_1_1'],
    ['Dog Food Lamb', '/BlackHawk/dp/B099999999/ref=pv_2d_sr_B099999999'],
  ] });
  assert.equal(coffee.queryReflected, true);
  assert.equal(dogs.queryReflected, true);
  assert.equal(coffee.paths.filter(p => dogs.paths.includes(p)).length, 0);
});
test('without an identity pattern, pathname counting is unchanged', () => {
  const result = inspect({ query: 'coffee beans', links: [
    ['Coffee Beans 1kg', '/Lavazza/dp/B012345678/ref=mp_s_a_1_1'],
    ['Pack', '/Lavazza/dp/B012345678/ref=pv_2d_sr_B012345678'],
  ] });
  assert.equal(result.productCount, 2);
  assert.equal(result.matchingCount, 1);
});
test('diagnostic reflection evidence is bounded, opt-in and does not change the verdict', () => {
  const base = { query: 'coffee beans', reflected: 'coffee bean', links: [
    ['Coffee Beans 1kg', '/Lavazza/dp/B012345678/ref=mp_s_a_1_1'],
    ['Dog Food Lamb', '/BlackHawk/dp/B099999999/ref=mp_s_a_1_2'],
  ], headings: [
    { text: '1-16 of over 3,000 results for "coffee bean"', id: 'search-title', className: 'a-size-base' },
    { text: 'x'.repeat(300), visible: false },
  ], headings2: [
    { text: 'Results for "coffee beans"', id: 'results-title' },
  ], searchInputs: [
    { value: 'coffee beans', id: 'twotabsearchtextbox', className: 'nav-input' },
  ] };
  const off = inspect({ ...base, diagnosticReflection: false });
  const on = inspect({ ...base, diagnosticReflection: true });
  assert.deepEqual(off.reflectionEvidence, []);
  assert.deepEqual(off.reflectionEvidenceCounts, {});
  for (const key of ['productCount', 'matchingCount', 'queryReflected', 'paths', 'matching', 'overflow', 'blockers']) {
    assert.deepEqual(on[key], off[key], key);
  }
  // The plan-selector candidate says 'coffee bean' (singularised): no exact
  // reflection, second term missing — attributed from booleans, no text out.
  assert.equal(on.queryReflected, false);
  assert.ok(on.reflectionEvidence.length <= 12);
  assert.ok(on.reflectionEvidence.every(e => !('text' in e)));
  const heading = on.reflectionEvidence.find(e => e.id === 'search-title');
  assert.deepEqual({ selector: heading.selector, tag: heading.tag, visible: heading.visible },
    { selector: 'h1', tag: 'h1', visible: true });
  assert.deepEqual(heading.termHits, [true, false]);
  assert.equal(heading.containsQuery, false);
  assert.equal(heading.reflectsExact, false);
  const h2 = on.reflectionEvidence.find(e => e.id === 'results-title');
  assert.deepEqual(
    { selector: h2.selector, termHits: h2.termHits, containsQuery: h2.containsQuery, reflectsExact: h2.reflectsExact },
    { selector: 'h2', termHits: [true, true], containsQuery: true, reflectsExact: false });
  const input = on.reflectionEvidence.find(e => e.id === 'twotabsearchtextbox');
  assert.equal(input.tag, 'input');
  assert.deepEqual(input.termHits, [true, true]);
  assert.equal(input.reflectsExact, true);
  assert.ok(on.reflectionEvidence.some(e => e.selector === 'input#twotabsearchtextbox'));
  assert.equal(on.reflectionEvidenceCounts.h1, 2);
  assert.equal(on.reflectionEvidenceCounts.h2, 1);
  assert.equal(on.reflectionEvidenceCounts['input[name=field-keywords]'], 1);
  assert.equal(on.reflectionEvidenceCounts['input#twotabsearchtextbox'], 1);
});
test('diagnostic evidence contains no page text, unrelated fields or secrets', () => {
  const result = inspect({ query: 'coffee beans', reflected: 'coffee beans',
    dialogs: ['Account greeting for member secret'], controls: ['GiftCardPin secret'],
    headings: [{ text: 'Results for "coffee beans"' }], diagnosticReflection: true });
  const serialized = JSON.stringify(result.reflectionEvidence);
  assert.equal(serialized.includes('secret'), false);
  assert.equal(serialized.includes('Account greeting'), false);
  assert.equal(serialized.includes('GiftCardPin'), false);
  assert.equal(serialized.includes('Results for'), false);
  assert.ok(result.reflectionEvidence.every(e => !('text' in e)));
});
test('inspection contains no mutation, credential or storage primitives', () => {
  assert.doesNotMatch(source, /\.click\s*\(|\.submit\s*\(|\bfetch\s*\(|XMLHttpRequest|document\.cookie|localStorage|sessionStorage/);
});
