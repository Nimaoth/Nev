const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

const html = fs.readFileSync(path.join(__dirname, "../assets/nev.html"), "utf8");
const script = html.match(/<script>([\s\S]*?)<\/script>/)[1];

async function launch({ isolated, secure = true, serviceWorker, sharedArrayBuffer = true }) {
  const elements = {
    canvas: { addEventListener() {} },
    status: {},
    "status-text": {},
    spinner: {},
  };
  const appended = [];
  let reloaded = false;
  const window = {
    crossOriginIsolated: isolated,
    isSecureContext: secure,
    location: {
      href: "https://example.com/nev/",
      reload() { reloaded = true; },
    },
    addEventListener() {},
  };
  const navigator = serviceWorker ? { serviceWorker } : {};
  const document = {
    getElementById(id) { return elements[id]; },
    createElement() { return {}; },
    body: { appendChild(element) { appended.push(element); } },
  };
  vm.runInNewContext(script, {
    window, navigator, document, URL, setTimeout, clearTimeout,
    SharedArrayBuffer: sharedArrayBuffer ? SharedArrayBuffer : undefined,
  });
  await new Promise(resolve => setImmediate(resolve));
  return { elements, appended, reloaded };
}

test("isolated pages load the WebAssembly launcher", async () => {
  const result = await launch({ isolated: true });
  assert.equal(result.appended.length, 1);
  assert.equal(result.appended[0].src, "https://example.com/nev/nev.js");
  assert.equal(result.reloaded, false);
});

test("unisolated pages register the worker before reloading", async () => {
  const urls = [];
  const serviceWorker = {
    async register(url) { urls.push(url); },
    ready: Promise.resolve(),
  };
  const result = await launch({ isolated: false, serviceWorker });
  assert.deepEqual(urls, ["https://example.com/nev/coi-serviceworker.js"]);
  assert.equal(result.reloaded, true);
  assert.equal(result.appended.length, 0);
});

test("insecure pages display an error without loading Nev", async () => {
  const result = await launch({ isolated: false, secure: false });
  assert.match(result.elements["status-text"].textContent, /HTTPS or localhost is required/);
  assert.equal(result.elements.spinner.hidden, true);
  assert.equal(result.appended.length, 0);
  assert.equal(result.reloaded, false);
});
