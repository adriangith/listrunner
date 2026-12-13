import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import vm from 'node:vm';

// Test the exact isolated-world script bundled in the native app against
// per-store fixture DOMs. Selectors come from each store's JSON, so a
// config change breaks this test instead of silently unfocusing. Offline
// only: fixtures are synthetic markup shaped like the storefront headers,
// not live-site certification (see VALIDATION.md).
const swift = readFileSync(new URL('../ListRunner/StoreShoppingView.swift', import.meta.url), 'utf8');
const source = swift.match(/private static let searchFieldFocusScript = #"""\n([\s\S]*?)\n    """#/)[1];
const coles = JSON.parse(readFileSync(new URL('../ListRunner/Resources/coles.json', import.meta.url), 'utf8'));
const woolworths = JSON.parse(readFileSync(new URL('../ListRunner/Resources/woolworths.json', import.meta.url), 'utf8'));

// Minimal selector matcher for the attribute forms the bundled configs use:
// tag, [attr], [attr="v"], [attr*="v"], optional trailing i flag, comma lists.
function matchesAlternative(element, alternative) {
  let rest = alternative.trim();
  const tag = rest.match(/^[a-zA-Z][\w-]*/);
  if (tag) {
    if (element.tag !== tag[0].toLowerCase()) return false;
    rest = rest.slice(tag[0].length);
  }
  while (rest.length) {
    const clause = rest.match(/^\[([^\]=*]+)(?:(\*?=)"([^"]*)"( *i)?)?\]/);
    if (!clause) throw new Error(`unsupported selector in fixture: ${alternative}`);
    const [, attr, op, rawValue, flag] = clause;
    const actual = element.attrs[attr];
    if (actual === undefined) return false;
    if (op) {
      const expected = flag ? rawValue.toLowerCase() : rawValue;
      const value = flag ? String(actual).toLowerCase() : String(actual);
      if (op === '=' && value !== expected) return false;
      if (op === '*=' && !value.includes(expected)) return false;
    }
    rest = rest.slice(clause[0].length);
  }
  return true;
}

function fixture() {
  const document = {
    activeElement: null,
    elements: [],
    querySelectorAll(selector) {
      if (typeof selector !== 'string' || !selector.trim() || selector.trim() === '[') {
        throw new Error('Invalid CSS');
      }
      const alternatives = selector.split(',').map((part) => part.trim()).filter(Boolean);
      return this.elements.filter((element) =>
        alternatives.some((alternative) => matchesAlternative(element, alternative)));
    },
  };
  const make = (options) => {
    const element = {
      tag: 'input',
      attrs: {},
      display: 'block', visibility: 'visible', opacity: '1',
      width: 220, height: 42, disabled: false, readOnly: false, isConnected: true,
      scrolled: false, selected: false,
      ...options,
      getBoundingClientRect() { return { width: this.width, height: this.height }; },
      getClientRects() { return this.display === 'none' || this.width === 0 ? [] : [1]; },
      focus() { document.activeElement = this; },
      select() { this.selected = true; },
      scrollIntoView() { this.scrolled = true; },
    };
    document.elements.push(element);
    return element;
  };
  const window = {};
  const context = vm.createContext({
    window, document,
    getComputedStyle: (element) => ({
      display: element.display, visibility: element.visibility, opacity: element.opacity,
    }),
  });
  vm.runInContext(source, context);
  return {
    document, make,
    focus: (selector) => window.__listRunnerFocusSearchField(selector),
  };
}

test('bundled configs provide a field selector for Coles and Woolworths only via JSON', () => {
  assert.ok(coles.search.fieldSelector.includes('data-testid="search-input"'));
  assert.ok(woolworths.search.fieldSelector.includes('Search products'));
  assert.match(source, /__listRunnerFocusSearchField/);
});

test('Coles fixture: visible search field is focused, hidden duplicate skipped', () => {
  const f = fixture();
  f.make({ attrs: { type: 'search', 'aria-label': 'Search' }, display: 'none', width: 0, height: 0 });
  const field = f.make({ attrs: { name: 'q', type: 'text', placeholder: 'Search products, brands and recipes' } });
  f.make({ attrs: { name: 'email', type: 'email', placeholder: 'Email address' } });
  assert.equal(f.focus(coles.search.fieldSelector), true);
  assert.equal(f.document.activeElement, field);
  assert.equal(field.scrolled, true);
  assert.equal(field.selected, true);
});

test('Woolworths fixture: placeholder-matched field focused, hidden search duplicate skipped', () => {
  const f = fixture();
  f.make({ attrs: { type: 'text', 'aria-label': 'Search' }, display: 'none', width: 0, height: 0 });
  const field = f.make({ attrs: { type: 'text', placeholder: 'Search products, recipes & ideas' } });
  assert.equal(f.focus(woolworths.search.fieldSelector), true);
  assert.equal(f.document.activeElement, field);
});

test('absent, hidden-only, disabled and invalid selectors return false without throwing', () => {
  const f = fixture();
  assert.equal(f.focus(coles.search.fieldSelector), false);

  f.make({ attrs: { name: 'q', type: 'search' }, display: 'none', width: 0 });
  f.make({ attrs: { name: 'q', type: 'search' }, disabled: true });
  f.make({ attrs: { type: 'search', placeholder: 'Search products' }, readOnly: true });
  assert.equal(f.focus(coles.search.fieldSelector), false);
  assert.equal(f.document.activeElement, null);

  assert.equal(f.focus('['), false);
  assert.equal(f.focus(''), false);
  assert.equal(f.focus('   '), false);
});

test('a field that refuses focus reports false so native code reloads the search', () => {
  const f = fixture();
  const stubborn = f.make({ attrs: { name: 'q', type: 'search' } });
  stubborn.focus = () => {};
  assert.equal(f.focus(coles.search.fieldSelector), false);
});
