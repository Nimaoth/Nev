const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const { test } = require("node:test");
const vm = require("node:vm");

const html = readFileSync(join(__dirname, "..", "assets", "nev.html"), "utf8");
const source = html.match(/<script>([\s\S]*?)<\/script>/)[1]
  .replace("startNev();", "globalThis.startup = startNev();");

async function launch(options = {}) {
  const elements = Object.fromEntries(["canvas", "status", "status-text", "spinner", "storage-error"]
    .map(name => [name, { hidden: false, addEventListener() {} }]));
  const scripts = [];
  const registrations = [];
  let reloads = 0;
  const context = vm.createContext({
    URL,
    SharedArrayBuffer: options.noSharedMemory ? undefined : SharedArrayBuffer,
    setTimeout: options.timeout ? callback => {
      queueMicrotask(callback);
      return 0;
    } : setTimeout,
    clearTimeout,
    document: {
      getElementById: name => elements[name],
      createElement: () => ({}),
      body: { appendChild: script => scripts.push(script) }
    },
    navigator: options.noServiceWorker ? {} : {
      serviceWorker: {
        controller: options.controller,
        register: async url => {
          registrations.push(url);
          if (options.registrationError) {
            throw new Error(options.registrationError);
          }
        },
        ready: options.timeout ? new Promise(() => {}) : Promise.resolve({})
      }
    },
    window: {
      crossOriginIsolated: options.isolated !== false,
      isSecureContext: options.secure !== false,
      location: {
        href: "https://example.com/Nev/index.html",
        reload: () => reloads++
      },
      addEventListener() {}
    }
  });
  vm.runInContext(source, context);
  await context.startup;
  return { elements, scripts, registrations, reloads, module: context.Module };
}

test("isolated servers load WASM directly without requiring a service worker", async () => {
  const result = await launch({ noServiceWorker: true });
  assert.equal(result.scripts.length, 1);
  assert.equal(result.scripts[0].src, "https://example.com/Nev/nev.js");
  assert.equal(result.reloads, 0);
});

test("static hosting registers a scoped worker and reloads without starting WASM", async () => {
  const result = await launch({ isolated: false });
  assert.deepEqual(result.registrations, ["https://example.com/Nev/coi-serviceworker.js"]);
  assert.equal(result.scripts.length, 0);
  assert.equal(result.reloads, 1);
});

for (const [name, options, message] of [
  ["insecure hosting", { secure: false }, /HTTPS or localhost/],
  ["unsupported browsers", { noServiceWorker: true }, /does not support/],
  ["registration failures", { registrationError: "Registration denied" }, /Registration denied/],
  ["activation timeouts", { timeout: true }, /Timed out/],
  ["failed isolation after reload", {
    controller: { scriptURL: "https://example.com/Nev/coi-serviceworker.js" }
  }, /could not be enabled/]
]) {
  test(`${name} show an error without loading WASM or reloading`, async () => {
    const result = await launch({ isolated: false, ...options });
    assert.match(result.elements["status-text"].textContent, message);
    assert.equal(result.elements.status.hidden, false);
    assert.equal(result.elements.spinner.hidden, true);
    assert.equal(result.scripts.length, 0);
    assert.equal(result.reloads, 0);
  });
}

test("missing shared memory is reported before loading WASM", async () => {
  const result = await launch({ noSharedMemory: true });
  assert.match(result.elements["status-text"].textContent, /SharedArrayBuffer is unavailable/);
  assert.equal(result.scripts.length, 0);
});

test("script download failures are visible in the loading screen", async () => {
  const result = await launch();
  result.scripts[0].onerror();
  assert.match(result.elements["status-text"].textContent, /could not load nev.js/);
  assert.equal(result.elements.status.hidden, false);
  assert.equal(result.elements.spinner.hidden, true);
});

test("persistence failures remain visible when the loading status changes", async () => {
  const result = await launch();
  result.module.onPersistenceError("quota exceeded");
  result.module.setStatus("");
  assert.match(result.elements["storage-error"].textContent, /quota exceeded/);
  assert.equal(result.elements["storage-error"].hidden, false);
});

function persistenceFixture(existingFiles = {}) {
  const files = new Map(Object.entries({
    "/nev-browser-seed/README.md": "original readme",
    "/nev-browser-seed/example.nim": 'echo "Nev"',
    "/nev-browser-seed/.git/HEAD": "ref: refs/heads/main\n",
    "/nev-browser-seed/.git/refs/heads/main": "example commit",
    "/nev-browser-seed/.git/objects/ab/cdef": new Uint8Array([0, 255, 42]),
    ...existingFiles
  }));
  const directories = new Set(["/home/web_user"]);
  for (const path of files.keys()) {
    for (let parent = path.slice(0, path.lastIndexOf("/")); parent; parent = parent.slice(0, parent.lastIndexOf("/"))) {
      directories.add(parent);
    }
  }
  const pending = [];
  const errors = [];
  let running = 0;
  let dependencies = 0;
  let persisted = 0;
  let mount;
  const idbfs = {
    queuePersist() { persisted++; },
    syncfs(_mount, populate, callback) { pending.push({ populate, callback }); }
  };
  const root = {
    mount: {},
    node_ops: {
      mknod() { return {}; },
      setattr() {}
    }
  };
  const fs = {
    mount(_type, _options, path) { mount = path; },
    lookupPath() { return { node: root }; },
    syncfs(populate, callback) { idbfs.syncfs({}, populate, callback); },
    analyzePath(path) { return { exists: files.has(path) || directories.has(path) }; },
    readdir(path) {
      const prefix = path + "/";
      return [".", "..", ...new Set([...files.keys(), ...directories]
        .filter(entry => entry.startsWith(prefix))
        .map(entry => entry.slice(prefix.length).split("/")[0]))];
    },
    stat(path) { return { mode: directories.has(path) ? 1 : 0 }; },
    isDir(mode) { return mode === 1; },
    mkdir(path) { directories.add(path); },
    readFile(path) { return files.get(path); },
    writeFile(path, contents) {
      files.set(path, contents);
      idbfs.queuePersist({});
    }
  };
  const context = vm.createContext({
    Module: { onPersistenceError: error => errors.push(error) },
    ENVIRONMENT_IS_PTHREAD: false,
    IDBFS: idbfs,
    FS: fs,
    addRunDependency() { dependencies++; },
    removeRunDependency() { dependencies--; },
    callMain() { running++; },
    abort(message) { throw new Error(message); }
  });
  vm.runInContext(readFileSync(join(__dirname, "..", "assets", "browser_persistence.js"), "utf8"), context);
  context.Module.preRun[0]();
  return {
    files, pending, errors, idbfs, root, context,
    get running() { return running; },
    get dependencies() { return dependencies; },
    get persisted() { return persisted; },
    get mount() { return mount; }
  };
}

test("persistent home restores before startup and seeds the repository only after embedded files initialize", () => {
  const fixture = persistenceFixture();
  assert.equal(fixture.mount, "/home/web_user");
  assert.equal(fixture.dependencies, 1);
  const restore = fixture.pending.shift();
  assert.equal(restore.populate, true);
  assert.equal(fixture.running, 0);
  restore.callback(null);
  assert.equal(fixture.dependencies, 0);
  fixture.context.Module.onRuntimeInitialized();
  assert.equal(fixture.files.get("/home/web_user/README.md"), "original readme");
  assert.equal(fixture.files.get("/home/web_user/example.nim"), 'echo "Nev"');
  assert.equal(fixture.files.get("/home/web_user/.git/HEAD"), "ref: refs/heads/main\n");
  assert.equal(fixture.files.get("/home/web_user/.git/refs/heads/main"), "example commit");
  assert.deepEqual(fixture.files.get("/home/web_user/.git/objects/ab/cdef"), new Uint8Array([0, 255, 42]));
  assert.equal(fixture.files.get("/home/web_user/.nev-browser-initialized"), "1\n");
  assert.equal(fixture.persisted, 0);
  const initialSave = fixture.pending.shift();
  assert.equal(initialSave.populate, false);
  assert.equal(fixture.running, 0);
  initialSave.callback(null);
  assert.equal(fixture.running, 1);
  fixture.idbfs.queuePersist({});
  assert.equal(fixture.persisted, 1);
  fixture.root.node_ops.mknod({}, "empty", 0, 0);
  const truncated = { mtime: Date.now() };
  const previousMtime = truncated.mtime;
  fixture.root.node_ops.setattr(truncated, { size: 0 });
  assert.ok(truncated.mtime > previousMtime);
  assert.equal(fixture.persisted, 3);
  fixture.idbfs.syncfs({}, false, () => {});
  fixture.pending.shift().callback("quota exceeded");
  assert.deepEqual(fixture.errors, ["quota exceeded"]);
});

test("an initialized home does not recreate a deleted README", () => {
  const fixture = persistenceFixture({ "/home/web_user/.nev-browser-initialized": "1\n" });
  fixture.pending.shift().callback(null);
  fixture.context.Module.onRuntimeInitialized();
  assert.equal(fixture.files.has("/home/web_user/README.md"), false);
  assert.equal(fixture.files.has("/home/web_user/example.nim"), false);
  assert.equal(fixture.files.has("/home/web_user/.git/HEAD"), false);
  assert.equal(fixture.running, 1);
  assert.equal(fixture.pending.length, 0);
});

test("truncating a restored file preserves a valid, increasing modification time", () => {
  const fixture = persistenceFixture({ "/home/web_user/.nev-browser-initialized": "1\n" });
  fixture.pending.shift().callback(null);
  fixture.context.Module.onRuntimeInitialized();
  const previousMtime = Date.now() + 1000;
  const restored = { mtime: new Date(previousMtime) };
  fixture.root.node_ops.setattr(restored, { size: 0 });
  assert.equal(restored.mtime, previousMtime + 1);
  assert.equal(fixture.persisted, 1);
});

test("first initialization does not overwrite existing files, including Git metadata", () => {
  const fixture = persistenceFixture({
    "/home/web_user/README.md": "user content",
    "/home/web_user/example.nim": "user example",
    "/home/web_user/.git/HEAD": "user branch"
  });
  fixture.pending.shift().callback(null);
  fixture.context.Module.onRuntimeInitialized();
  assert.equal(fixture.files.get("/home/web_user/README.md"), "user content");
  assert.equal(fixture.files.get("/home/web_user/example.nim"), "user example");
  assert.equal(fixture.files.get("/home/web_user/.git/HEAD"), "user branch");
  fixture.pending.shift().callback(null);
  assert.equal(fixture.running, 1);
});

test("initial restore or seed save failures abort before starting the editor", () => {
  const restoreFailure = persistenceFixture();
  assert.throws(() => restoreFailure.pending.shift().callback("restore failed"), /restore failed/);
  assert.equal(restoreFailure.running, 0);

  const saveFailure = persistenceFixture();
  saveFailure.pending.shift().callback(null);
  saveFailure.context.Module.onRuntimeInitialized();
  assert.throws(() => saveFailure.pending.shift().callback("save failed"), /save failed/);
  assert.equal(saveFailure.running, 0);
});
