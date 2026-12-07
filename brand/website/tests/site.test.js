const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');

const websiteRoot = path.resolve(__dirname, '..');
const html = fs.readFileSync(path.join(websiteRoot, 'index.html'), 'utf8');
const css = fs.readFileSync(path.join(websiteRoot, 'styles.css'), 'utf8');
const script = fs.readFileSync(path.join(websiteRoot, 'script.js'), 'utf8');

class FakeClassList {
  constructor() {
    this.values = new Set();
  }

  add(value) { this.values.add(value); }
  remove(value) { this.values.delete(value); }
  contains(value) { return this.values.has(value); }
  toggle(value, force) {
    const enabled = force === undefined ? !this.contains(value) : force;
    if (enabled) this.add(value);
    else this.remove(value);
    return enabled;
  }
}

class FakeElement {
  constructor(name) {
    this.name = name;
    this.attributes = new Map();
    this.classList = new FakeClassList();
    this.hidden = false;
    this.listeners = new Map();
    this.children = [];
    this.textContent = '';
  }

  addEventListener(type, callback) {
    const callbacks = this.listeners.get(type) || [];
    callbacks.push(callback);
    this.listeners.set(type, callbacks);
  }

  dispatch(type, event = {}) {
    for (const callback of this.listeners.get(type) || []) callback(event);
  }

  setAttribute(name, value) { this.attributes.set(name, value); }
  getAttribute(name) { return this.attributes.get(name) ?? null; }
  contains(target) { return target === this || this.children.includes(target); }
  querySelector(selector) { return selector === 'a' ? this.children[0] : null; }
  querySelectorAll(selector) { return selector === 'a' ? this.children : []; }
  focus() { this.ownerDocument.activeElement = this; }
}

function runSiteScript({ mobile = true, reducedMotion = false, intersectionObserver = true } = {}) {
  const root = new FakeElement('html');
  const menuButton = new FakeElement('menu button');
  const siteNav = new FakeElement('navigation');
  const firstLink = new FakeElement('first link');
  const secondLink = new FakeElement('second link');
  const year = new FakeElement('year');
  const revealItem = new FakeElement('reveal item');
  const documentListeners = new Map();
  const windowListeners = new Map();
  const queries = {
    '(max-width: 760px)': { matches: mobile },
    '(prefers-reduced-motion: reduce)': { matches: reducedMotion },
  };

  siteNav.children = [firstLink, secondLink];
  const document = {
    documentElement: root,
    activeElement: null,
    querySelector(selector) {
      return new Map([
        ['.menu-toggle', menuButton],
        ['#site-nav', siteNav],
        ['#year', year],
      ]).get(selector) || null;
    },
    querySelectorAll(selector) { return selector === '.reveal' ? [revealItem] : []; },
    addEventListener(type, callback) {
      const callbacks = documentListeners.get(type) || [];
      callbacks.push(callback);
      documentListeners.set(type, callbacks);
    },
  };

  for (const element of [root, menuButton, siteNav, firstLink, secondLink, year, revealItem]) {
    element.ownerDocument = document;
  }

  const observed = [];
  class FakeIntersectionObserver {
    constructor(callback) { this.callback = callback; }
    observe(item) { observed.push(item); }
    unobserve(item) { this.unobserved = item; }
  }

  const window = {
    matchMedia(query) { return queries[query]; },
    addEventListener(type, callback) {
      const callbacks = windowListeners.get(type) || [];
      callbacks.push(callback);
      windowListeners.set(type, callbacks);
    },
  };
  if (intersectionObserver) window.IntersectionObserver = FakeIntersectionObserver;

  const context = { document, window, Date };
  if (intersectionObserver) context.IntersectionObserver = FakeIntersectionObserver;
  vm.runInNewContext(script, context, { filename: 'script.js' });

  return {
    document,
    firstLink,
    menuButton,
    observed,
    queries,
    revealItem,
    root,
    siteNav,
    dispatchDocument(type, event) {
      for (const callback of documentListeners.get(type) || []) callback(event);
    },
    dispatchWindow(type, event = {}) {
      for (const callback of windowListeners.get(type) || []) callback(event);
    },
  };
}

test('content and navigation have usable no-JavaScript defaults', () => {
  assert.match(css, /\.reveal\s*\{\s*opacity:\s*1;\s*transform:\s*none;/);
  assert.match(css, /\.reveal-enhanced \.reveal\s*\{\s*opacity:\s*0;/);
  assert.match(css, /\.menu-toggle\s*\{\s*display:\s*none;/);
  assert.match(css, /@media \(max-width: 760px\)[\s\S]*?\.nav-links\s*\{\s*display:\s*flex;/);
  assert.match(css, /\.nav-links a:hover, \.nav-links a:focus-visible/);
  assert.match(css, /@media \(max-width: 360px\)[\s\S]*?h1\s*\{\s*font-size:\s*46px;/);
  assert.match(html, /<div class="nav-links" id="site-nav">[\s\S]*href="#features"/);
});

test('mobile navigation opens with focus and Escape closes back to the toggle', () => {
  const page = runSiteScript();

  assert.equal(page.siteNav.hidden, true);
  assert.equal(page.menuButton.getAttribute('aria-expanded'), 'false');
  assert.equal(page.root.classList.contains('nav-enhanced'), true);

  page.menuButton.dispatch('click');
  assert.equal(page.siteNav.hidden, false);
  assert.equal(page.siteNav.classList.contains('is-open'), true);
  assert.equal(page.document.activeElement, page.firstLink);

  page.dispatchDocument('keydown', { key: 'Escape' });
  assert.equal(page.siteNav.hidden, true);
  assert.equal(page.menuButton.getAttribute('aria-expanded'), 'false');
  assert.equal(page.document.activeElement, page.menuButton);
});

test('mobile navigation closes on an outside click, link selection, and resize', () => {
  const page = runSiteScript();
  const outside = new FakeElement('outside');

  page.menuButton.dispatch('click');
  page.dispatchDocument('click', { target: outside });
  assert.equal(page.siteNav.hidden, true);
  assert.equal(page.document.activeElement, page.menuButton);

  page.menuButton.dispatch('click');
  page.firstLink.dispatch('click');
  assert.equal(page.siteNav.hidden, true);
  assert.equal(page.document.activeElement, page.menuButton);

  page.menuButton.dispatch('click');
  page.queries['(max-width: 760px)'].matches = false;
  page.dispatchWindow('resize');
  assert.equal(page.siteNav.hidden, false);
  assert.equal(page.menuButton.getAttribute('aria-expanded'), 'false');
});

test('reveal hiding is enabled only when the animation can run', () => {
  const enhanced = runSiteScript();
  assert.equal(enhanced.root.classList.contains('reveal-enhanced'), true);
  assert.deepEqual(enhanced.observed, [enhanced.revealItem]);

  const withoutObserver = runSiteScript({ intersectionObserver: false });
  assert.equal(withoutObserver.root.classList.contains('reveal-enhanced'), false);

  const reduced = runSiteScript({ reducedMotion: true });
  assert.equal(reduced.root.classList.contains('reveal-enhanced'), false);
  assert.match(css, /@media \(prefers-reduced-motion: reduce\)[\s\S]*?\.reveal-enhanced \.reveal\s*\{\s*opacity:\s*1;\s*transform:\s*none;/);
});

test('every page shares the site chrome and sends Join the beta through /beta', () => {
  const pages = ['index.html', 'privacy.html', 'support.html', 'press.html', '404.html'];
  for (const name of pages) {
    const page = fs.readFileSync(path.join(websiteRoot, name), 'utf8');
    assert.match(page, /<div class="nav-links" id="site-nav">/, name);
    assert.match(page, /<button class="menu-toggle"/, name);
    assert.match(page, /href="\/?styles\.css"/, name);
    for (const link of page.match(/<a [^>]*data-beta-link[^>]*>/g) || []) {
      assert.match(link, /href="\/beta"/, `${name}: ${link}`);
    }
  }
  const vercel = JSON.parse(fs.readFileSync(path.join(websiteRoot, 'vercel.json'), 'utf8'));
  assert.equal(vercel.cleanUrls, true);
  assert.ok(vercel.redirects.some((redirect) => redirect.source === '/beta'));
  assert.doesNotMatch(css, /fonts\.googleapis/);
});

test('every page links to the source through /source', () => {
  const pages = ['index.html', 'privacy.html', 'support.html', 'press.html', '404.html'];
  for (const name of pages) {
    const page = fs.readFileSync(path.join(websiteRoot, name), 'utf8');
    assert.match(page, /<a href="\/source">Source<\/a>/, name);
  }
  const vercel = JSON.parse(fs.readFileSync(path.join(websiteRoot, 'vercel.json'), 'utf8'));
  const source = vercel.redirects.find((redirect) => redirect.source === '/source');
  assert.match(source.destination, /^https:\/\/github\.com\//);
});

test('/beta goes to the public TestFlight link, which the support page also gives', () => {
  const vercel = JSON.parse(fs.readFileSync(path.join(websiteRoot, 'vercel.json'), 'utf8'));
  const beta = vercel.redirects.find((redirect) => redirect.source === '/beta');
  assert.match(beta.destination, /^https:\/\/testflight\.apple\.com\/join\/\w+$/);
  const support = fs.readFileSync(path.join(websiteRoot, 'support.html'), 'utf8');
  assert.ok(support.includes(`href="${beta.destination}"`));
});
