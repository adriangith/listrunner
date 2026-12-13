import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import vm from 'node:vm';

const swift = readFileSync(new URL('../ListRunner/StoreProductSelection.swift', import.meta.url), 'utf8');
const source = swift.match(/static let script = #"""\n([\s\S]*?)\n    """#/)[1];
const coles = JSON.parse(readFileSync(new URL('../ListRunner/Resources/coles.json', import.meta.url), 'utf8'));
const ikea = JSON.parse(readFileSync(new URL('../ListRunner/Resources/ikeaAU.json', import.meta.url), 'utf8'));
const bikes99 = JSON.parse(readFileSync(new URL('../ListRunner/Resources/bikes99AU.json', import.meta.url), 'utf8'));
const amazonAU = JSON.parse(readFileSync(new URL('../ListRunner/Resources/amazonAU.json', import.meta.url), 'utf8'));
const config = {
  productURLPattern: '_p(\\d+)$',
  grid: {containerSelector: '.tile', titleSelector: '.title', linkSelector: 'a'},
  detail: {containerSelector: 'main', titleSelector: 'h1'},
};

function fixture({detail = false, origin = {left: 0, top: 0}} = {}) {
  const timers = new Map(), frames = new Map(), listeners = new Map(), roots = [], created = [], observers = [];
  let serial = 0;
  function listen(name, fn) { if (!listeners.has(name)) listeners.set(name, new Set()); listeners.get(name).add(fn); }
  function unlisten(name, fn) { listeners.get(name)?.delete(fn); }
  const window = {scrollX: 0, scrollY: 0, addEventListener: listen, removeEventListener: unlisten};
  class Observer {
    constructor(callback) { this.callback = callback; this.active = true; this.nodes = new Set(); observers.push(this); }
    observe(node) { this.nodes.add(node); }
    unobserve(node) { this.nodes.delete(node); }
    disconnect() { this.active = false; this.nodes.clear(); }
  }
  class Mutations extends Observer {}
  class Sizes extends Observer {}
  class Node {
    constructor(text = '') {
      this.textContent = text; this.isConnected = true; this.nodes = {};
      this.style = {setProperty() {}, removeProperty() {}};
      this.box = {left: 10, top: 100, width: 180, height: 300, right: 190, bottom: 400};
      this.events = {}; this.children = [];
    }
    querySelectorAll(selector) { if (selector === '[') throw Error('CSS'); return this.nodes[selector] || []; }
    getClientRects() { return this.isConnected && !this.hidden ? [this.box] : []; }
    get innerText() { return this.textContent; }
    getBoundingClientRect() {
      const left = this.box.left - window.scrollX, top = this.box.top - window.scrollY;
      return {...this.box, left, top, right: left + this.box.width, bottom: top + this.box.height};
    }
    closest() { return this.hidden ? this : null; }
    contains(node) { return node === this || this.children.includes(node); }
    remove() { this.isConnected = false; }
    attachShadow() { return this; }
    appendChild(node) { this.children.push(node); return node; }
    setAttribute() {}
    addEventListener(name, fn) { this.events[name] = fn; }
  }
  const tile = new Node(), title = new Node('2x LED lights, 75 mm'), link = new Node('link');
  link.href = 'https://www.bunnings.com.au/lights_p0123456';
  tile.nodes = {'.title': [title], a: [link]};
  const main = new Node(), heading = new Node('2x LED lights, 75 mm');
  main.nodes = {h1: [heading]};
  const document = {
    visibilityState: 'visible', documentElement: new Node(),
    body: Object.assign(new Node(), {appendChild(node) { roots.push(node); }}),
    nodes: {'.tile': [tile], main: [main]},
    querySelectorAll(selector) { if (selector === '[') throw Error('CSS'); return this.nodes[selector] || []; },
    createElement(tag) {
      const node = new Node(); node.tag = tag;
      if (tag === 'div') node.box = {...origin, width: 0, height: 0};
      created.push(node); return node;
    },
    addEventListener: listen, removeEventListener: unlisten,
    elementFromPoint() { return tile; },
  };
  const location = {href: detail ? link.href : 'https://www.bunnings.com.au/search/products?q=lights'};
  const context = vm.createContext({config: structuredClone(config), hosts: ['www.bunnings.com.au'],
    pathPrefix: '', requestID: 'test-request', chooseLabel: 'Choose product', allowGrid: true,
    window, document, location, URL, innerWidth: 402, innerHeight: 874,
    getComputedStyle: () => ({display: 'block', visibility: 'visible', opacity: '1'}),
    MutationObserver: Mutations, ResizeObserver: Sizes,
    requestAnimationFrame(fn) { const id = ++serial; frames.set(id, fn); return id; },
    cancelAnimationFrame(id) { frames.delete(id); },
    setTimeout(fn) { const id = ++serial; timers.set(id, fn); return id; }, clearTimeout(id) { timers.delete(id); },
  });
  return {context, document, window, location, tile, title, link, heading, main, roots, timers, frames, Node,
    start() { return vm.runInContext(`(async () => {${source}\n})()`, context); },
    tick() { const pending = [...frames.values()]; frames.clear(); for (const fn of pending) fn(); },
    mutate(target = tile) { for (const o of observers) if (o.active && o instanceof Mutations) o.callback([{target}]); },
    resize() { for (const o of observers) if (o.active && o instanceof Sizes) o.callback([]); },
    expire() { for (const fn of [...timers.values()]) fn(); },
    event(name) { for (const fn of [...(listeners.get(name) || [])]) fn(); },
    buttons() { return created.filter(n => n.tag === 'button' && n.isConnected); },
    tap(button = this.buttons()[0]) {
      let prevented = false, stopped = false;
      button.events.click({isTrusted: true, detail: 1, clientX: 50, clientY: 150,
        preventDefault() { prevented = true; }, stopImmediatePropagation() { stopped = true; }});
      assert.ok(prevented && stopped, 'selection tap is consumed');
    },
    assertClean() {
      assert.equal(timers.size, 0);
      assert.equal(frames.size, 0);
      assert.ok(observers.every(o => !o.active));
      assert.ok(roots.every(root => !root.isConnected));
      assert.equal([...listeners.values()].reduce((sum, set) => sum + set.size, 0), 0);
      assert.equal(window.__listRunnerCancelProductSelection, undefined);
      assert.equal(window.__listRunnerProductSelectionID, undefined);
    },
  };
}

test('product page reads its exact heading without adding selection DOM', async () => {
  const f = fixture({detail: true});
  const value = await f.start();
  assert.equal(value.name, '2x LED lights, 75 mm');
  assert.equal(value.productID, '0123456');
  assert.equal(f.roots.length, 0); f.assertClean();
});

function colesFixture({detail = false} = {}) {
  const f = fixture(), profile = coles.productSelection;
  f.context.config = structuredClone(profile);
  f.context.hosts = coles.allowedHosts;
  f.title.textContent = f.heading.textContent = 'Coles Full Cream Milk | 3L';
  f.link.href = 'https://www.coles.com.au/product/coles-full-cream-milk-3l-8150288';
  f.location.href = detail ? f.link.href : 'https://www.coles.com.au/search/products?q=milk';
  f.tile.nodes = {[profile.grid.titleSelector]: [f.title], [profile.grid.linkSelector]: [f.link, f.link]};
  f.main.nodes = {[profile.detail.titleSelector]: [f.heading]};
  f.document.nodes = {[profile.grid.containerSelector]: [f.tile], [profile.detail.containerSelector]: [f.main]};
  return f;
}

test('Coles opts into reviewed grid/detail selection without changing cart capabilities or trust', () => {
  assert.equal(coles.schemaVersion, 8);
  assert.equal(coles.automationSchemaVersion, 2);
  assert.deepEqual(coles.capabilities, {search: true, cartDetection: true, cartUndo: true});
  assert.deepEqual(coles.allowedHosts, ['www.coles.com.au', 'coles.com.au']);
  assert.equal(coles.productSelection.productURLPattern, coles.cart.productURLPattern);
  assert.equal(coles.productSelection.grid.containerSelector, '[data-testid="product-tile"]');
  assert.equal(coles.productSelection.grid.titleSelector, 'a[href*="/product/"] h2.product__title');
  assert.equal(coles.productSelection.detail.containerSelector, '[data-testid="product-buy"]');
  assert.equal(coles.productSelection.detail.titleSelector, 'h1[data-testid="title"]');
});

test('Coles grid consumes selection, deduplicates image/title links and preserves the full product name', async () => {
  const f = colesFixture();
  let clicks = 0;
  f.link.click = f.tile.click = () => { clicks++; };
  const pending = f.start();
  assert.equal(f.buttons().length, 1);
  f.tap();
  const product = await pending;
  assert.equal(product.name, 'Coles Full Cream Milk | 3L');
  assert.equal(product.productID, '8150288');
  assert.equal(clicks, 0); f.assertClean();
});

test('Coles detail reads only its product-buy heading, not recommendation tiles or purchase quantity', async () => {
  const f = colesFixture({detail: true});
  f.title.textContent = 'Recommended milk | 2L';
  const product = await f.start();
  assert.equal(product.name, 'Coles Full Cream Milk | 3L');
  assert.equal(product.productID, '8150288');
  assert.deepEqual(Object.keys(product).sort(), ['name', 'productID']);
  assert.equal(f.roots.length, 0); f.assertClean();
});

for (const [name, change] of [
  ['missing grid title', f => { f.title.textContent = ''; }],
  ['ambiguous grid title', f => { f.tile.nodes[coles.productSelection.grid.titleSelector].push(new f.Node('Other milk')); }],
  ['foreign product link', f => { f.link.href = 'https://evil.coles.com.au/product/milk-8150288'; }],
  ['invalid product identity', f => { f.link.href = 'https://www.coles.com.au/product/milk-no-id'; }],
]) {
  test(`Coles selection falls back for ${name}`, async () => {
    const f = colesFixture(); change(f);
    assert.equal(await f.start(), null); f.assertClean();
  });
}

test('Coles missing/ambiguous detail heading never substitutes a recommendation', async () => {
  for (const ambiguous of [false, true]) {
    const f = colesFixture({detail: true});
    f.main.nodes[coles.productSelection.detail.titleSelector] = ambiguous
      ? [f.heading, new f.Node('Other product')] : [];
    assert.equal(await f.start(), null);
    assert.equal(f.roots.length, 0); f.assertClean();
  }
});

// Public IKEA AU markup reviewed 17 Nov 2026: the product family and description
// share a heading; price, rating and purchase controls are outside it. Detail
// headings live in the price package, not the cart engine's purchase container.
function ikeaFixture({detail = false} = {}) {
  const f = fixture(), profile = ikea.productSelection;
  f.context.config = structuredClone(profile);
  f.context.hosts = ikea.allowedHosts;
  f.context.pathPrefix = '/au/en/';
  f.title.textContent = f.heading.textContent = 'DRAGON\nSpoon, stainless steel, 19 cm';
  f.link.href = 'https://www.ikea.com/au/en/p/dragon-spoon-stainless-steel-40515525/';
  f.location.href = detail ? f.link.href : 'https://www.ikea.com/au/en/search/?q=spoon';
  f.tile.nodes = {[profile.grid.titleSelector]: [f.title], [profile.grid.linkSelector]: [f.link, f.link]};
  f.main.nodes = {[profile.detail.titleSelector]: [f.heading]};
  f.document.nodes = {[profile.grid.containerSelector]: [f.tile], [profile.detail.containerSelector]: [f.main]};
  return f;
}

test('IKEA opts into explicit AU grid/detail selection without changing cart capabilities or trust', () => {
  assert.equal(ikea.schemaVersion, 8);
  assert.equal(ikea.automationSchemaVersion, 5);
  assert.deepEqual(ikea.capabilities, {search: true, cartDetection: true, cartUndo: true});
  assert.deepEqual(ikea.allowedHosts, ['www.ikea.com', 'ikea.com']);
  assert.equal(ikea.productSelection.productURLPattern, ikea.cart.productURLPattern);
  assert.equal(ikea.productSelection.grid.containerSelector, "[data-testid='plp-product-card']");
  assert.equal(ikea.productSelection.grid.titleSelector, '.plp-price-module__information h3');
  assert.equal(ikea.productSelection.grid.linkSelector, "a[href*='/au/en/p/']");
  assert.equal(ikea.productSelection.detail.containerSelector, '.pipf-price-package__price-module-wrapper');
  assert.equal(ikea.productSelection.detail.titleSelector, '.pipcom-price-module__information h1');
});

test('IKEA grid preserves family, description and commas, deduplicates links and consumes the retailer tap', async () => {
  const f = ikeaFixture();
  let clicks = 0;
  f.tile.click = f.link.click = () => { clicks++; };
  const pending = f.start();
  assert.equal(f.buttons().length, 1);
  f.tap();
  const product = await pending;
  assert.equal(product.name, 'DRAGON Spoon, stainless steel, 19 cm');
  assert.equal(product.productID, '40515525');
  assert.equal(clicks, 0); f.assertClean();
});

for (const detail of [false, true]) {
  test(`IKEA ${detail ? 'detail' : 'grid'} preserves Unicode and leading-zero article numbers`, async () => {
    const f = ikeaFixture({detail});
    f.title.textContent = f.heading.textContent = 'FÖRNUFT\nFork, stainless steel, 19 cm';
    f.link.href = 'https://www.ikea.com/au/en/p/foernuft-fork-stainless-steel-00428484/';
    if (detail) f.location.href = f.link.href;
    const pending = f.start();
    if (!detail) f.tap();
    assert.deepEqual({...await pending}, {name: 'FÖRNUFT Fork, stainless steel, 19 cm', productID: '00428484'});
    f.assertClean();
  });
}

test('IKEA detail reads the dedicated heading rather than recommendations or purchase quantity', async () => {
  const f = ikeaFixture({detail: true});
  f.title.textContent = 'Recommended spoon';
  const product = await f.start();
  assert.deepEqual({...product}, {name: 'DRAGON Spoon, stainless steel, 19 cm', productID: '40515525'});
  assert.equal(f.roots.length, 0); f.assertClean();
});

for (const [name, change] of [
  ['missing title', f => { f.title.textContent = ''; }],
  ['ambiguous title', f => { f.tile.nodes[ikea.productSelection.grid.titleSelector].push(new f.Node('Other spoon')); }],
  ['foreign host', f => { f.link.href = 'https://shop.ikea.com/au/en/p/dragon-spoon-40515525/'; }],
  ['foreign locale', f => { f.link.href = 'https://www.ikea.com/us/en/p/dragon-spoon-40515525/'; }],
  ['non-HTTPS link', f => { f.link.href = 'http://www.ikea.com/au/en/p/dragon-spoon-40515525/'; }],
  ['invalid article', f => { f.link.href = 'https://www.ikea.com/au/en/p/dragon-spoon-4051552/'; }],
  ['composite article', f => { f.link.href = 'https://www.ikea.com/au/en/p/dragon-spoon-s40515525/'; }],
  ['variant links in the same tile', f => {
    const other = new f.Node();
    other.href = 'https://www.ikea.com/au/en/p/dragon-fork-80515528/';
    f.tile.nodes[ikea.productSelection.grid.linkSelector].push(other);
  }],
]) {
  test(`IKEA grid falls back for ${name}`, async () => {
    const f = ikeaFixture(); change(f);
    assert.equal(await f.start(), null); f.assertClean();
  });
}

for (const [name, change] of [
  ['missing heading', f => { f.main.nodes[ikea.productSelection.detail.titleSelector] = []; }],
  ['ambiguous heading', f => { f.main.nodes[ikea.productSelection.detail.titleSelector].push(new f.Node('Other spoon')); }],
  ['hidden heading', f => { f.heading.hidden = true; }],
  ['ambiguous detail container', f => { f.document.nodes[ikea.productSelection.detail.containerSelector].push(f.main); }],
]) {
  test(`IKEA detail rejects ${name} without substituting a recommendation`, async () => {
    const f = ikeaFixture({detail: true}); change(f);
    assert.equal(await f.start(), null);
    assert.equal(f.roots.length, 0); f.assertClean();
  });
}

test('IKEA grid rechecks article identity on selection and cleans up stale shields', async () => {
  const f = ikeaFixture(), pending = f.start();
  f.link.href = 'https://www.ikea.com/au/en/p/dragon-fork-80515528/';
  f.tap();
  assert.equal(await pending, null); f.assertClean();
});

test('IKEA assistive grid uses manual entry while detail still reads its heading', async () => {
  const grid = ikeaFixture(); grid.context.allowGrid = false;
  assert.equal(await grid.start(), null);
  assert.equal(grid.roots.length, 0); grid.assertClean();
  const detail = ikeaFixture({detail: true}); detail.context.allowGrid = false;
  assert.equal((await detail.start()).productID, '40515525'); detail.assertClean();
});

// Public 99 Bikes markup reviewed 13 Dec 2026: Shopify product cards carry the
// full name in the title link and every card link shares one /products/ handle;
// the detail heading is h1.product__title inside the main title block.
function bikesFixture({detail = false} = {}) {
  const f = fixture(), profile = bikes99.productSelection;
  f.context.config = structuredClone(profile);
  f.context.hosts = bikes99.allowedHosts;
  f.title.textContent = f.heading.textContent = 'MET Vinci MIPS Helmet White';
  f.link.href = 'https://99bikes.com.au/products/met-vinci-mips-helmet-white-2022';
  f.location.href = detail ? f.link.href : 'https://99bikes.com.au/search?q=helmet';
  f.tile.nodes = {[profile.grid.titleSelector]: [f.title], [profile.grid.linkSelector]: [f.link, f.link, f.link]};
  f.main.nodes = {[profile.detail.titleSelector]: [f.heading]};
  f.document.nodes = {[profile.grid.containerSelector]: [f.tile], [profile.detail.containerSelector]: [f.main]};
  return f;
}

test('99 Bikes opts into explicit grid/detail selection without cart capabilities or trust changes', () => {
  assert.equal(bikes99.schemaVersion, 8);
  assert.equal(bikes99.automationSchemaVersion, 2);
  assert.deepEqual(bikes99.capabilities, {search: false, cartDetection: false, cartUndo: false});
  assert.equal(bikes99.cart, null);
  assert.deepEqual(bikes99.allowedHosts, ['99bikes.com.au', 'www.99bikes.com.au']);
  assert.equal(bikes99.productSelection.productURLPattern, '^/products/([a-z0-9-]+)/?$');
  assert.equal(bikes99.productSelection.grid.containerSelector, '.product-card');
  assert.equal(bikes99.productSelection.grid.titleSelector, '.product-card__title a');
  assert.equal(bikes99.productSelection.grid.linkSelector, 'a[href*="/products/"]');
  assert.equal(bikes99.productSelection.detail.containerSelector, 'main .product__block--title');
  assert.equal(bikes99.productSelection.detail.titleSelector, 'h1.product__title');
  assert.equal(bikes99.search.fieldSelector, 'input[type="search"][name="q"]');
});

test('99 Bikes grid deduplicates image, title and details links sharing one handle', async () => {
  const f = bikesFixture();
  let clicks = 0;
  f.tile.click = f.link.click = () => { clicks++; };
  const pending = f.start();
  assert.equal(f.buttons().length, 1);
  f.tap();
  const product = await pending;
  assert.deepEqual({...product}, {name: 'MET Vinci MIPS Helmet White', productID: 'met-vinci-mips-helmet-white-2022'});
  assert.equal(clicks, 0); f.assertClean();
});

test('99 Bikes detail reads the main product heading, not recommendations', async () => {
  const f = bikesFixture({detail: true});
  f.title.textContent = 'Recommended helmet';
  const product = await f.start();
  assert.deepEqual({...product}, {name: 'MET Vinci MIPS Helmet White', productID: 'met-vinci-mips-helmet-white-2022'});
  assert.equal(f.roots.length, 0); f.assertClean();
});

for (const [name, change] of [
  ['missing title', f => { f.title.textContent = ''; }],
  ['ambiguous title', f => { f.tile.nodes[bikes99.productSelection.grid.titleSelector].push(new f.Node('Other helmet')); }],
  ['NZ host', f => { f.link.href = 'https://www.99bikes.co.nz/products/met-vinci-mips-helmet-white-2022'; }],
  ['foreign subdomain', f => { f.link.href = 'https://shop.99bikes.com.au/products/met-vinci-mips-helmet-white-2022'; }],
  ['non-HTTPS link', f => { f.link.href = 'http://99bikes.com.au/products/met-vinci-mips-helmet-white-2022'; }],
  ['collection link', f => { f.link.href = 'https://99bikes.com.au/collections/helmets'; }],
  ['variant links in the same tile', f => {
    const other = new f.Node();
    other.href = 'https://99bikes.com.au/products/pedal-jaguar-2-29-electric-mountain-bike-black';
    f.tile.nodes[bikes99.productSelection.grid.linkSelector].push(other);
  }],
]) {
  test(`99 Bikes grid falls back for ${name}`, async () => {
    const f = bikesFixture(); change(f);
    assert.equal(await f.start(), null); f.assertClean();
  });
}

for (const [name, change] of [
  ['missing heading', f => { f.main.nodes[bikes99.productSelection.detail.titleSelector] = []; }],
  ['ambiguous heading', f => { f.main.nodes[bikes99.productSelection.detail.titleSelector].push(new f.Node('Other helmet')); }],
  ['hidden heading', f => { f.heading.hidden = true; }],
  ['ambiguous detail container', f => { f.document.nodes[bikes99.productSelection.detail.containerSelector].push(f.main); }],
]) {
  test(`99 Bikes detail rejects ${name} without substituting a recommendation`, async () => {
    const f = bikesFixture({detail: true}); change(f);
    assert.equal(await f.start(), null);
    assert.equal(f.roots.length, 0); f.assertClean();
  });
}

// Amazon AU uses the same ASIN product routes as other Amazon marketplaces:
// /dp/<ASIN> (optionally after a slug) and /gp/product/<ASIN>. The stable
// identity is the ten-character ASIN; US hosts are never trusted here.
function amazonFixture({detail = false} = {}) {
  const f = fixture(), profile = amazonAU.productSelection;
  f.context.config = structuredClone(profile);
  f.context.hosts = amazonAU.allowedHosts;
  f.title.textContent = f.heading.textContent = 'Example Coffee Beans, Dark Roast 1kg';
  f.link.href = 'https://www.amazon.com.au/Example-Coffee-Beans/dp/B07FZ646VQ';
  f.location.href = detail ? 'https://www.amazon.com.au/dp/B07FZ646VQ' : 'https://www.amazon.com.au/s?k=coffee+beans';
  f.tile.nodes = {[profile.grid.titleSelector]: [f.title], [profile.grid.linkSelector]: [f.link, f.link]};
  f.main.nodes = {[profile.detail.titleSelector]: [f.heading]};
  f.document.nodes = {[profile.grid.containerSelector]: [f.tile], [profile.detail.containerSelector]: [f.main]};
  return f;
}

test('Amazon AU opts into explicit ASIN grid/detail selection without cart capabilities or trust changes', () => {
  assert.equal(amazonAU.schemaVersion, 8);
  assert.equal(amazonAU.automationSchemaVersion, 2);
  assert.deepEqual(amazonAU.capabilities, {search: false, cartDetection: false, cartUndo: false});
  assert.equal(amazonAU.cart, null);
  assert.deepEqual(amazonAU.allowedHosts, ['www.amazon.com.au', 'amazon.com.au']);
  assert.equal(amazonAU.productSelection.productURLPattern, '(?:/dp/|/gp/product/)([A-Z0-9]{10})(?:/|$)');
  assert.equal(amazonAU.productSelection.grid.containerSelector, 'div.s-result-item[data-asin]');
  assert.equal(amazonAU.productSelection.grid.titleSelector, 'h2');
  assert.equal(amazonAU.productSelection.grid.linkSelector, 'a[href*="/dp/"]');
  assert.equal(amazonAU.productSelection.detail.containerSelector, 'h1#title');
  assert.equal(amazonAU.productSelection.detail.titleSelector, '#productTitle');
  assert.equal(amazonAU.search.fieldSelector, '#twotabsearchtextbox');
});

test('Amazon AU grid deduplicates links sharing one ASIN and preserves commas in the title', async () => {
  const f = amazonFixture();
  let clicks = 0;
  f.tile.click = f.link.click = () => { clicks++; };
  const pending = f.start();
  assert.equal(f.buttons().length, 1);
  f.tap();
  const product = await pending;
  assert.deepEqual({...product}, {name: 'Example Coffee Beans, Dark Roast 1kg', productID: 'B07FZ646VQ'});
  assert.equal(clicks, 0); f.assertClean();
});

for (const detail of [false, true]) {
  test(`Amazon AU ${detail ? 'detail' : 'grid'} accepts /gp/product/ ASIN routes`, async () => {
    const f = amazonFixture({detail});
    f.link.href = 'https://www.amazon.com.au/gp/product/B07FZ646VQ';
    if (detail) f.location.href = f.link.href;
    const pending = f.start();
    if (!detail) f.tap();
    assert.deepEqual({...await pending}, {name: 'Example Coffee Beans, Dark Roast 1kg', productID: 'B07FZ646VQ'});
    f.assertClean();
  });
}

test('Amazon AU detail reads #productTitle, not recommendations', async () => {
  const f = amazonFixture({detail: true});
  f.title.textContent = 'Recommended coffee';
  const product = await f.start();
  assert.deepEqual({...product}, {name: 'Example Coffee Beans, Dark Roast 1kg', productID: 'B07FZ646VQ'});
  assert.equal(f.roots.length, 0); f.assertClean();
});

for (const [name, change] of [
  ['missing title', f => { f.title.textContent = ''; }],
  ['ambiguous title', f => { f.tile.nodes[amazonAU.productSelection.grid.titleSelector].push(new f.Node('Other coffee')); }],
  ['US host', f => { f.link.href = 'https://www.amazon.com/Example/dp/B07FZ646VQ'; }],
  ['foreign subdomain', f => { f.link.href = 'https://shop.amazon.com.au/dp/B07FZ646VQ'; }],
  ['non-HTTPS link', f => { f.link.href = 'http://www.amazon.com.au/dp/B07FZ646VQ'; }],
  ['short ASIN', f => { f.link.href = 'https://www.amazon.com.au/dp/B07FZ646V'; }],
  ['lowercase ASIN', f => { f.link.href = 'https://www.amazon.com.au/dp/b07fz646vq'; }],
  ['variant links in the same tile', f => {
    const other = new f.Node();
    other.href = 'https://www.amazon.com.au/Other/dp/B08N5WRWNW';
    f.tile.nodes[amazonAU.productSelection.grid.linkSelector].push(other);
  }],
]) {
  test(`Amazon AU grid falls back for ${name}`, async () => {
    const f = amazonFixture(); change(f);
    assert.equal(await f.start(), null); f.assertClean();
  });
}

for (const [name, change] of [
  ['missing heading', f => { f.main.nodes[amazonAU.productSelection.detail.titleSelector] = []; }],
  ['ambiguous heading', f => { f.main.nodes[amazonAU.productSelection.detail.titleSelector].push(new f.Node('Other coffee')); }],
  ['hidden heading', f => { f.heading.hidden = true; }],
  ['ambiguous detail container', f => { f.document.nodes[amazonAU.productSelection.detail.containerSelector].push(f.main); }],
]) {
  test(`Amazon AU detail rejects ${name} without substituting a recommendation`, async () => {
    const f = amazonFixture({detail: true}); change(f);
    assert.equal(await f.start(), null);
    assert.equal(f.roots.length, 0); f.assertClean();
  });
}

test('assistive grid activation uses native fallback without exposing website shields', async () => {
  const grid = fixture(); grid.context.allowGrid = false;
  assert.equal(await grid.start(), null);
  assert.equal(grid.roots.length, 0); grid.assertClean();
  const detail = fixture({detail: true}); detail.context.allowGrid = false;
  assert.equal((await detail.start()).name, '2x LED lights, 75 mm'); detail.assertClean();
});

test('grid installs shields outside the tiles and consumes selection without website click', async () => {
  const f = fixture();
  let websiteClicks = 0;
  f.link.click = () => { websiteClicks++; };
  const pending = f.start();
  assert.equal(f.buttons().length, 1);
  assert.equal(f.tile.children.length, 0);
  f.tap();
  assert.equal((await pending).name, '2x LED lights, 75 mm');
  assert.equal(websiteClicks, 0); f.assertClean();
});

test('layout updates retain the same tappable shield and update its position', async () => {
  const f = fixture(), pending = f.start(), button = f.buttons()[0];
  f.tile.box.top = 50;
  f.mutate();
  f.tick();
  assert.equal(f.buttons()[0], button);
  assert.equal(button.style.top, '50px');
  f.tap(); assert.ok(await pending); f.assertClean();
});

test('window scrolling needs no JavaScript position update or timer tick', async () => {
  const f = fixture(), pending = f.start(), button = f.buttons()[0];
  assert.match(f.roots[0].style.cssText, /position:absolute/);
  assert.match(button.style.cssText, /position:absolute/);
  assert.equal(button.style.top, '100px');
  f.window.scrollY = 80; f.window.scrollX = 7;
  assert.equal(f.tile.getBoundingClientRect().top, 20);
  assert.equal(button.style.top, '100px', 'document-relative geometry never chases viewport scrolling');
  assert.equal(f.frames.size, 0, 'normal scrolling stays correct before any JS callback runs');
  f.tap(); assert.equal((await pending).name, '2x LED lights, 75 mm'); f.assertClean();
});

test('positioned body origins are measured instead of assumed to be zero', async () => {
  const f = fixture({origin: {left: 5, top: 40}}), pending = f.start();
  assert.equal(f.buttons()[0].style.left, '5px');
  assert.equal(f.buttons()[0].style.top, '60px');
  f.window.scrollY = 50;
  f.tap(); assert.ok(await pending); f.assertClean();
});

test('nested scroll geometry is coalesced into one frame without recreating controls', async () => {
  const f = fixture(), pending = f.start(), button = f.buttons()[0];
  f.tile.box.top = 30;
  for (let i = 0; i < 10; i++) f.event('scroll');
  assert.equal(f.frames.size, 1);
  f.tick(); assert.equal(f.buttons()[0], button); assert.equal(button.style.top, '30px');
  f.tap(); assert.ok(await pending); f.assertClean();
});

test('resize and mutation callbacks share one frame and discover newly rendered/offscreen tiles', async () => {
  const f = fixture(), pending = f.start(), button = f.buttons()[0];
  const tile = new f.Node(), title = new f.Node('New product'), link = new f.Node();
  link.href = 'https://www.bunnings.com.au/new_p2222222';
  tile.box.top = 1200; tile.nodes = {'.title': [title], a: [link]};
  f.document.nodes['.tile'].push(tile);
  f.tile.box.width = 200;
  f.resize(); f.mutate(); f.event('resize');
  assert.equal(f.frames.size, 1);
  f.tick(); assert.equal(f.buttons().length, 2); assert.equal(button.style.width, '200px');
  const other = f.buttons()[1]; assert.equal(other.style.top, '1200px');
  f.window.scrollY = 1100; f.document.elementFromPoint = () => tile;
  f.tap(other); assert.equal((await pending).name, 'New product'); f.assertClean();
});

test('own layer mutations do not start a geometry feedback loop; pending frames cancel on exit', async () => {
  const f = fixture(), pending = f.start();
  f.mutate(f.roots[0]); assert.equal(f.frames.size, 0);
  f.mutate(); assert.equal(f.frames.size, 1);
  f.window.__listRunnerCancelProductSelection();
  assert.equal(await pending, null); f.assertClean();
  f.resize(); f.event('scroll'); f.tick(); f.assertClean();
});

test('missing observer support falls back without adding document controls', async () => {
  const f = fixture(); f.context.ResizeObserver = undefined;
  assert.equal(await f.start(), null); assert.equal(f.roots.length, 0); f.assertClean();
});

for (const [name, change] of [
  ['recycled ID', f => { f.link.href = 'https://www.bunnings.com.au/other_p9999999'; }],
  ['changed title', f => { f.title.textContent = 'Other product'; }],
  ['detached tile', f => { f.tile.isConnected = false; }],
  ['unrefreshed geometry', f => { f.tile.box.top = 200; }],
  ['occluded tile', f => { f.document.elementFromPoint = () => null; }],
  ['same-document navigation', f => { f.location.href += '&page=2'; }],
]) {
  test(`selection rejects ${name}`, async () => {
    const f = fixture(), pending = f.start(); change(f); f.tap();
    assert.equal(await pending, null); f.assertClean();
  });
}

for (const [name, change] of [
  ['explicit cancel', f => f.window.__listRunnerCancelProductSelection()],
  ['navigation', f => f.event('pagehide')],
  ['background', f => { f.document.visibilityState = 'hidden'; f.event('visibilitychange'); }],
  ['timeout', f => f.expire()],
  ['root removed by site', f => { f.roots[0].remove(); f.mutate(f.document.body); f.tick(); }],
]) {
  test(`${name} removes all shields and listeners`, async () => {
    const f = fixture(), pending = f.start(); change(f);
    assert.equal(await pending, null); f.assertClean();
  });
}

for (const raw of ['http://www.bunnings.com.au/x_p1', 'https://user:pass@www.bunnings.com.au/x_p1',
  'https://www.bunnings.com.au:444/x_p1', 'https://www.bunnings.com.au.attacker.test/x_p1']) {
  test(`rejects untrusted link ${raw}`, async () => {
    const f = fixture(); f.link.href = raw;
    assert.equal(await f.start(), null); f.assertClean();
  });
}

test('two different product links in one tile fail closed', async () => {
  const f = fixture(); f.tile.nodes.a.push({...f.link, href: 'https://www.bunnings.com.au/other_p2',
    isConnected: true, getClientRects: () => [1], getBoundingClientRect: () => f.link.box, closest: () => null});
  assert.equal(await f.start(), null); f.assertClean();
});

test('conflicting or hidden headings never choose a recommendation on a detail page', async () => {
  const f = fixture({detail: true}); f.heading.hidden = true;
  assert.equal(await f.start(), null); f.assertClean();
});

test('invalid CSS and missing profiles fall back without leftover page changes', async () => {
  const f = fixture(); f.context.config.grid.containerSelector = '[';
  assert.equal(await f.start(), null); f.assertClean();
  const missing = fixture(); missing.context.config = null;
  assert.equal(await missing.start(), null); missing.assertClean();
});

test('native source confines reads and cancellation to the request and isolated world', () => {
  const source = readFileSync(new URL('../ListRunner/StoreShoppingView.swift', import.meta.url), 'utf8');
  assert.match(source, /let url = webView.url, store.allows\(url\)/);
  assert.match(source, /productSelectionRequest == request/);
  assert.match(source, /documentGeneration == generation, view.url == url/);
  assert.match(source, /contentWorld: automationWorld/);
  assert.match(source, /func endInteraction\(\) \{\s*cancelStoreProductSelection\(\)/);
  const resume = source.split('func resumeAfterStoreProductSelection(itemID: UUID)')[1].split('func chooseStoreProduct')[0];
  assert.doesNotMatch(resume, /beginInteraction|search\(for:|loadStoreURL/);
  assert.doesNotMatch(swift.match(/static let script[\s\S]*/)[0], /fetch\(|\.click\(|localStorage|sessionStorage|document.cookie/);
  assert.doesNotMatch(swift.match(/static let script[\s\S]*/)[0], /setInterval/);
});

test('rail control wording and fade follow uncovered width without a delayed animation', () => {
  assert.match(swift, /Text\(armed \? "Release to add" : "Pull to add"\)/);
  assert.match(swift, /accessibilityLabel\("Add item to your list"\)/);
  assert.match(swift, /StoreProductRailEndControl\(uncoveredWidth: layout\.leadingWidth/);
  assert.match(swift, /StoreProductRailEndControl\(uncoveredWidth: layout\.trailingWidth/);
  assert.match(swift, /return fraction \* fraction/);
  assert.match(swift, /\.opacity\(opacity\)/);
  assert.match(swift, /if uncoveredWidth >= 44/);
  assert.match(swift, /if uncoveredWidth > 0/);
  assert.doesNotMatch(swift, /Add store item to list/);
});

test('rail sides capture insertion position through review, manual entry and persistence', () => {
  assert.match(swift, /insertion: \.start\) \{ action\(\.start\) \}/);
  assert.match(swift, /insertion: \.end\) \{ action\(\.end\) \}/);
  assert.match(swift, /let insertion: ShoppingLists\.AdditionPosition/);
  assert.match(swift, /LabeledContent\("Position"\)/);
  const view = readFileSync(new URL('../ListRunner/StoreShoppingView.swift', import.meta.url), 'utf8');
  assert.match(view, /saveStoreProduct\(name, quantity: quantity, insertion: draft\.insertion\)/);
  assert.match(view, /StoreProductDraft\(name: name, insertion: insertion\)/);
  assert.match(view, /StoreProductDraft\(name: "", insertion: storeProductInsertion\)/);
  assert.match(view, /Button \{ beginStoreProductSelection\(at: \.start\) \} label:/);
  const lists = readFileSync(new URL('../ListRunner/GroceryListScreen.swift', import.meta.url), 'utf8');
  assert.match(lists, /to: store, allItems: allItems, context: modelContext, insertion: insertion/);
  assert.match(lists, /to: owner, allItems: allItems, context: modelContext, insertion: insertion/);
});

test('successful product saves reveal their persisted UUID without changing the active item', () => {
  const view = readFileSync(new URL('../ListRunner/StoreShoppingView.swift', import.meta.url), 'utf8');
  const save = view.split('private func saveStoreProduct(')[1].split('private func handleAssistiveProductSelection')[0];
  assert.match(save, /guard let id = onAddStoreProduct\(name, quantity, insertion\) else \{ return false \}/);
  assert.match(save, /storeProductRevealID = id/);
  assert.match(save, /isCollapsed = false/);
  assert.doesNotMatch(save, /selectedID\s*=|onSelectionChange|select\(|beginInteraction|searchTerm/);
  assert.match(view, /onChange\(of: storeProductRevealID\)/);
  assert.match(view, /onChange\(of: storeProductDraft\?\.id\)/);
  assert.match(view, /items\.contains\(where: \{ \$0\.id == id \}\)/);
  assert.match(view, /railEndPadding\(for: items\.first/);
  assert.match(view, /railEndPadding\(for: items\.last/);
  const lists = readFileSync(new URL('../ListRunner/GroceryListScreen.swift', import.meta.url), 'utf8');
  assert.equal((lists.match(/return promoted\.first\?\.id/g) || []).length, 2,
    'both screens return the inserted or merged identity, not a guessed name or list index');
});

test('faster fade is bounded, full when exposed and one-quarter opacity when half covered', () => {
  // Execute the simple scalar Swift formula, not a separately copied fade curve.
  const body = swift.match(/private var opacity: Double \{([\s\S]*?)\n    \}/)[1]
    .replace(/let /g, 'const ').replace(/\bmin\(/g, 'Math.min(')
    .replace(/\bmax\(/g, 'Math.max(').replace(/\bDouble\(/g, 'Number(');
  const opacity = new Function('uncoveredWidth', body);
  assert.equal(opacity(88), 1);
  assert.equal(opacity(44), 0.25);
  assert.equal(opacity(0), 0);
  assert.equal(opacity(-10), 0);
  assert.equal(opacity(100), 1);
  let previous = 0;
  for (let width = 0; width <= 88; width++) {
    const value = opacity(width);
    assert.ok(value >= previous && value <= width / 88 + Number.EPSILON);
    previous = value;
  }
});

test('expanded and product-selection modes omit the hidden collapsed-bar controls', () => {
  const view = readFileSync(new URL('../ListRunner/StoreShoppingView.swift', import.meta.url), 'utf8');
  const inset = view.split('.safeAreaInset(edge: .bottom, spacing: 0) {')[1].split('VStack(spacing: 0)')[0];
  assert.match(inset, /if isCollapsed && !choosingStoreProduct \{\s*collapsedBar/);
  assert.match(inset, /\.frame\(height: 70\)/);
  assert.doesNotMatch(inset, /\.opacity\(|height:.*\?.*: 0/);
});

test('both rail Add labels sit lower without moving the slots into navigation controls', () => {
  const label = swift.split('struct StoreProductAddLabel: View {')[1].split('struct StoreProductAddButton')[0];
  assert.match(label, /\.padding\(\.top, 24\)/);
  assert.match(label, /\.frame\(minHeight: 88\)/);
  const rail = swift.split('struct StoreProductRailAddControls: View')[1].split('struct StoreProductReview')[0];
  assert.match(rail, /height: 222, alignment: \.bottomLeading/);
  assert.doesNotMatch(rail, /offset\([^)]*y:/);
});

test('Cancel retains the mounted rail and does not scroll when clearing a previous reveal', () => {
  const view = readFileSync(new URL('../ListRunner/StoreShoppingView.swift', import.meta.url), 'utf8');
  assert.match(view, /\}\)\s*\}\s*\/\/ Keep the same ScrollView alive[\s\S]*?ZStack\(alignment: \.bottom\)/);
  assert.match(view, /opacity\(choosingStoreProduct \? 0 : 1 - collapseProgress\)/);
  assert.match(view, /frame\(height: hidesExpandedPanel \? 0 : 330/);
  assert.match(view, /hidesExpandedPanel: Bool \{ isCollapsed \|\| choosingStoreProduct \|\| items\.isEmpty \}/);
  const reveal = view.split('.onChange(of: storeProductRevealID)')[1].split('.onChange(of: activeCardRecentreRequest)')[0];
  assert.match(reveal, /if let id = storeProductRevealID/);
  assert.doesNotMatch(reveal, /railScrollTargetID/);
  const dismiss = view.split('.onChange(of: storeProductDraft?.id)')[1].split('private func railEndPadding')[0];
  assert.match(dismiss, /draftID == nil, let id = storeProductRevealID/);
  const cancel = view.split('private func cancelStoreProductSelection')[1].split('private func resumeAfterStoreProductSelection')[0];
  assert.doesNotMatch(cancel, /scrollTo|selectedID\s*=|select\(/);
});

test('selection omits navigation/hint subtrees and Add shortcut belongs to a bounded control', () => {
  const view = readFileSync(new URL('../ListRunner/StoreShoppingView.swift', import.meta.url), 'utf8');
  assert.match(view, /if !choosingStoreProduct \{ navigationControls \}/);
  assert.match(view, /!hasCollapsedShoppingCards && !isCollapsed && !choosingStoreProduct/);
  const rail = view.split('private func expandedPanel')[1].split('private func railEndPadding')[0];
  assert.doesNotMatch(rail, /accessibilityAction\(named: Text\("Add item to your list"\)/);
  const card = view.split('private func card(_ item: GroceryItem)')[1].split('private func cardBackground')[0];
  assert.match(card, /accessibilityAction\(named: Text\("Add item to your list"\)/);
});

test('full Add labels paint behind real cards; only uncovered transparent hit slots are overlaid', () => {
  const view = readFileSync(new URL('../ListRunner/StoreShoppingView.swift', import.meta.url), 'utf8');
  const background = view.split('.backgroundPreferenceValue(StoreProductRailEdges.self)')[1].split('.overlayPreferenceValue')[0];
  assert.match(background, /StoreProductRailAddLabels/);
  assert.match(background, /leadingCardMinX: edges\["leading"\]\.map \{ proxy\[\$0\]\.minX \}/);
  assert.match(background, /trailingCardMaxX: edges\["trailing"\]\.map \{ proxy\[\$0\]\.maxX \}/);
  const labels = swift.split('struct StoreProductRailAddLabels: View')[1].split('struct StoreProductRailEdges')[0];
  assert.match(labels, /allowsHitTesting\(false\)/);
  assert.match(labels, /accessibilityHidden\(true\)/);
  const label = swift.split('struct StoreProductRailEndLabel: View')[1].split('struct StoreProductRailLayout')[0];
  assert.doesNotMatch(label, /\.clipped\(|\.mask\(|frame\(width: uncoveredWidth/);
  const button = swift.split('struct StoreProductAddButton: View')[1].split('struct StoreProductRailEndControl')[0];
  assert.match(button, /Color\.clear\s*\.frame\(width: width, height: 88\)/);
  assert.doesNotMatch(button, /StoreProductAddLabel\(\)/);
  // Pull-to-add replaced the touch target: touches fall through to the rail,
  // while assistive technologies still activate Add directly.
  assert.match(button, /\.allowsHitTesting\(false\)/);
  assert.match(button, /\.accessibilityAction \{ action\(\) \}/);
  assert.doesNotMatch(button, /Button\(/);
  assert.match(view, /if item\.id == items\.first\?\.id \{ edges\["leading"\] = anchor \}/);
  assert.match(view, /if item\.id == items\.last\?\.id \{ edges\["trailing"\] = anchor \}/);
});

test('exposed widths follow card body edges without the old twelve-point spacer gap', () => {
  function formula(name) {
    const expression = swift.match(new RegExp(`var ${name}: CGFloat \\{ (.*?) \\}`))[1]
      .replace(/\bmin\(/g, 'Math.min(').replace(/\bmax\(/g, 'Math.max(');
    return new Function('width', 'inset', 'leadingCardMinX', 'trailingCardMaxX', `return ${expression}`);
  }
  const leading = formula('leadingWidth'), trailing = formula('trailingWidth');
  for (const exposure of [0, 20, 44, 70, 88, 100]) {
    assert.equal(leading(402, 21, 21 + exposure, null), Math.min(88, exposure));
    assert.equal(trailing(402, 21, null, 402 - 21 - exposure), Math.min(88, exposure));
  }
  assert.equal(leading(402, 21, null, null), 0);
  assert.equal(trailing(402, 21, null, null), 0);
  assert.equal(leading(402, 21, 91, null), 70, 'no early cut at spacer edge x=79');
});

test('single-card direction requires intentional horizontal movement, not tiny/vertical gestures', () => {
  const source = swift.split('enum StoreProductSingleCardReveal {')[1].split('struct StoreProductRailAddLabels')[0];
  const condition = source.match(/guard (.*?) else \{ return nil \}/)[1]
    .replace(/, /g, ' && ').replace(/\babs\(/g, 'Math.abs(');
  const direction = source.match(/return (horizontal > 0 \? \.start : \.end)/)[1]
    .replace(/\.start/g, '"start"').replace(/\.end/g, '"end"');
  const position = new Function('horizontal', 'vertical', `return (${condition}) ? (${direction}) : null`);
  assert.equal(position(64, 0), 'start');
  assert.equal(position(-64, 0), 'end');
  for (const dx of [-63, -40, -24, -12, 0, 12, 24, 40, 63]) assert.equal(position(dx, 0), null);
  assert.equal(position(40, 50), null);
  assert.equal(position(-40, -50), null);
  assert.equal(position(50, 40), null, 'diagonal boundary is not an intentional horizontal swipe');
  assert.equal(position(-90, 20), 'end');
});

test('single-card side gates visuals and targets together, without selecting or affecting multi-card scrolling', () => {
  const labels = swift.split('struct StoreProductRailAddLabels: View')[1].split('struct StoreProductRailEdges')[0];
  const controls = swift.split('struct StoreProductRailAddControls: View')[1].split('struct StoreProductReview')[0];
  for (const source of [labels, controls]) {
    assert.match(source, /leadingVisibility/);
    assert.match(source, /trailingVisibility/);
    assert.match(source, /layout\.isSingleCard/);
    assert.match(source, /max\(0, -revealValue\)/);
    assert.match(source, /max\(0, revealValue\)/);
    assert.match(source, /var animatableData: CGFloat/);
    assert.match(source, /revealValue = min\(1, max\(-1, newValue\)\)/);
  }
  const view = readFileSync(new URL('../ListRunner/StoreShoppingView.swift', import.meta.url), 'utf8');
  assert.match(view, /singleCardAddPosition: ShoppingLists\.AdditionPosition = \.start/);
  assert.equal((view.match(/isSingleCard: items\.count == 1\), revealValue: singleCardPullValue/g) || []).length, 2);
  assert.match(view, /scrollDisabled\(items\.count == 1 \|\| overlayDrag\.axis == \.vertical\)/);
  const change = view.split('.onChanged { value in')[1].split('.onEnded')[0];
  assert.match(change, /items\.count == 1/);
  assert.match(change, /singleCardPullValue = StoreProductSingleCardReveal\.pullValue/);
  assert.match(change, /withAnimation\(reduceMotion \? \.easeOut\(duration: 0\.12\) : \.smooth\(duration: 0\.22\)\)/);
  assert.doesNotMatch(change, /disablesAnimations = true|withTransaction/);
  assert.doesNotMatch(change, /singleCardAddPosition =(?!=)/);
  assert.doesNotMatch(change, /selectedID\s*=|onSelectionChange|select\(|beginInteraction|searchTerm|\.position\s*=/);
  assert.match(view, /Button\("Show Add at start of list"\)/);
  assert.match(view, /Button\("Show Add at end of list"\)/);
});

test('recognized card taps trigger immediately without a cancellation latch or scroll cooldown', () => {
  const view = readFileSync(new URL('../ListRunner/StoreShoppingView.swift', import.meta.url), 'utf8');
  const style = view.split('private struct StoreCardTapButtonStyle: PrimitiveButtonStyle {')[1].split('struct StoreShoppingView: View')[0];
  const callback = style.match(/\.onTapGesture \{([\s\S]*?)\n            \}/)[1];
  assert.doesNotMatch(callback, /cancelled|overlayDrag|isTouching|Task|sleep|asyncAfter/);
  const activate = new Function('isEnabled', 'configuration', callback.replace('guard isEnabled else { return }', 'if (!isEnabled) { return; }'));
  let count = 0;
  const button = {trigger() { count++; }};
  activate(false, button); assert.equal(count, 0);
  activate(true, button); assert.equal(count, 1);
  activate(true, button); assert.equal(count, 2, 'successive recognized taps do not wait for parent gesture reset');
  assert.doesNotMatch(view + swift, /StoreCardPressTracking|cardPress|press\.cancelled/);
});

test('card buttons use contact-local tap recognition without competing with multi-card scrolling', () => {
  const view = readFileSync(new URL('../ListRunner/StoreShoppingView.swift', import.meta.url), 'utf8');
  const style = view.split('private struct StoreCardTapButtonStyle: PrimitiveButtonStyle {')[1].split('struct StoreShoppingView: View')[0];
  const tap = style.split('.onTapGesture {')[1].split('.accessibilityAddTraits')[0];
  assert.match(tap, /guard isEnabled else \{ return \}[\s\S]*configuration\.trigger\(\)/);
  assert.doesNotMatch(style, /DragGesture\(|@State|@GestureState|\.highPriorityGesture|\.simultaneousGesture/,
    'buttons must not claim the pan before the rail ScrollView');
  assert.match(style, /\.accessibilityAddTraits\(\.isButton\)/);
  assert.match(style, /\.accessibilityAction \{ if isEnabled \{ configuration\.trigger\(\) \} \}/);
  assert.equal((view.match(/\.buttonStyle\(StoreCardTapButtonStyle\(\)\)/g) || []).length, 4,
    'status, search glyph, card selection and collapse use contact-local taps');
  assert.match(view, /\.simultaneousGesture\(TapGesture\(\)\.onEnded \{ select\(item\) \}\)/);
});

test('only the multi-card rail receives immediate content touches with scoped lifecycle cleanup', () => {
  const view = readFileSync(new URL('../ListRunner/StoreShoppingView.swift', import.meta.url), 'utf8');
  assert.match(view, /\.padding\(\.bottom, 14\)\s*\.background\(railTouchHandling\)/);
  assert.match(view, /StoreCardRailTouchHandling\(enabled: items\.count > 1,/);
  // Pull-to-add observes the rail's own pan as a target, never replacing it.
  assert.match(view, /panGestureRecognizer\.addTarget\(self, action: #selector\(handleRailPan/);
  assert.match(view, /panGestureRecognizer\.removeTarget\(self, action: #selector\(handleRailPan/);
  const anchor = view.split('private final class StoreCardRailTouchAnchor: UIView {')[1].split('private final class StoreCardRailTouchObserver')[0];
  assert.match(anchor, /isUserInteractionEnabled = false/);
  assert.match(anchor, /accessibilityElementsHidden = true/);
  assert.match(anchor, /guard enabled, window != nil else \{ detach\(\); return \}/);
  assert.match(anchor, /var ancestor = superview[\s\S]*ancestor = view\.superview/);
  assert.match(anchor, /guard rail !== scrollView else \{ return \}/);
  assert.match(anchor, /originalTouchDelay = scrollView\.delaysContentTouches\s*scrollView\.delaysContentTouches = false/);
  for (const property of ['cancelsTouchesInView', 'delaysTouchesBegan', 'delaysTouchesEnded']) {
    assert.ok(anchor.includes(`observer.${property} = false`));
  }
  const detach = anchor.split('func detach() {')[1];
  assert.match(detach, /rail\.removeGestureRecognizer\(observer\)/);
  assert.match(detach, /rail\.delaysContentTouches = originalTouchDelay/);
  assert.match(view, /static func dismantleUIView\([\s\S]*?view\.detach\(\)/);
  assert.doesNotMatch(anchor, /UIApplication|connectedScenes|WKWebView|\.delegate =|panGestureRecognizer\.(isEnabled|delegate)/);
});

test('touch-down interrupts rail motion at its visible offset without becoming a tap or pan recognizer', () => {
  const view = readFileSync(new URL('../ListRunner/StoreShoppingView.swift', import.meta.url), 'utf8');
  const observer = view.split('private final class StoreCardRailTouchObserver: UIGestureRecognizer {')[1].split('struct StoreShoppingView: View')[0];
  assert.match(observer, /override func touchesBegan/);
  assert.match(observer, /if let rail, !rail\.isDragging/);
  assert.match(observer, /let visibleOffset = rail\.layer\.presentation\(\)\?\.bounds\.origin \?\? rail\.contentOffset/);
  assert.match(observer, /rail\.setContentOffset\(visibleOffset, animated: false\)/);
  assert.match(observer, /state = \.failed/);
  assert.doesNotMatch(observer, /state = \.(began|changed|ended|recognized)|trigger\(|primaryAction\(|markAdded\(|markPending\(|Task|asyncAfter|sleep|removeAllAnimations/);
});

test('interactive pull fades through zero and elastic displacement has increasing resistance', () => {
  const helper = swift.split('enum StoreProductSingleCardReveal {')[1].split('struct StoreProductRailAddLabels')[0];
  const body = helper.match(/static func pullValue\(origin: CGFloat, horizontal: CGFloat\) -> CGFloat \{([\s\S]*?)\n    \}/)[1]
    .replace(/let /g, 'const ').replace(/\bmin\(/g, 'Math.min(')
    .replace(/\bmax\(/g, 'Math.max(').replace(/\babs\(/g, 'Math.abs(');
  const value = new Function('origin', 'horizontal', body);
  assert.equal(value(-1, 0), -1);
  assert.equal(value(-1, -8), -1);
  assert.equal(value(-1, -22), -0.5);
  assert.equal(value(-1, -36), 0);
  assert.equal(value(-1, -50), 0.5);
  assert.equal(value(-1, -64), 1);
  assert.equal(value(-1, -200), 1);
  assert.equal(value(1, 22), 0.5);
  assert.equal(value(1, 36), 0);
  assert.equal(value(1, 50), -0.5);
  assert.equal(value(1, 64), -1);
  for (let x = -200; x <= 200; x++) {
    const v = value(-1, x);
    assert.ok(!(Math.max(0, -v) > 0 && Math.max(0, v) > 0), 'never paint both sides');
  }
  const expression = helper.match(/return (84 \* horizontal.*)/)[1].replace(/\babs\(/g, 'Math.abs(');
  const displacement = new Function('horizontal', `return ${expression}`);
  assert.equal(displacement(0), 0);
  assert.equal(displacement(-64), -displacement(64));
  assert.ok(displacement(64) < 64 && displacement(10000) < 84);
  assert.ok(displacement(100) - displacement(80) < displacement(40) - displacement(20));
  const view = readFileSync(new URL('../ListRunner/StoreShoppingView.swift', import.meta.url), 'utf8');
  assert.match(view, /withAnimation\(reduceMotion \? \.easeOut\(duration: 0\.15\) : \.spring\(response: 0\.42, dampingFraction: 0\.72\)\)/);
  assert.match(view, /\.onEnded[\s\S]*?settleSingleCardAdd\(at: position\)/);
});
