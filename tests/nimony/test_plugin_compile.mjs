// Run with a freshly built WASM toolchain: node --test tests/nimony/test_plugin_compile.mjs
import assert from 'node:assert/strict';
import { test } from 'node:test';
import {
  compileApiConvenienceProbe,
  compileCommandApiProbe,
  compileChannelProbe,
  compileHello,
  compileProcessProbe,
  compileRenderProbe,
  compileSettingsSessionRegistersProbe,
  compileTextEditorProbe,
  compileVfsEventsEditorProbe,
} from '../../tools/compile_hello_nimony.mjs';

test('compile Nimony API convenience wrappers', async () => {
  const result = await compileApiConvenienceProbe();
  assert.ok(result.wasm, result.diagnostics);
  const module = await WebAssembly.compile(result.wasm);
  const imports = WebAssembly.Module.imports(module);
  for (const [moduleName, names] of [
    ['nev:plugins/settings', ['get-setting-raw', 'set-setting-raw']],
    ['nev:plugins/session', ['get-session-data', 'set-session-data']],
    ['nev:plugins/text-editor', ['get-setting-raw', 'set-setting-raw']],
    ['nev:plugins/events', ['listen-event']],
  ]) {
    for (const name of names) {
      assert.ok(imports.some((entry) => entry.module === moduleName && entry.name === name),
        `Missing ${moduleName}.${name}: ${JSON.stringify(imports)}`);
    }
  }
  const stubs = {};
  for (const entry of imports) {
    assert.equal(entry.kind, 'function', `Unexpected non-function import: ${JSON.stringify(entry)}`);
    (stubs[entry.module] ??= {})[entry.name] = () => 0;
  }
  const logOutput = [];
  const instanceRef = { value: undefined };
  assert.ok(stubs.env?.nim_write, 'Missing env.nim_write');
  stubs.env.nim_write = (fd, buffer, length) => {
    logOutput.push(new TextDecoder().decode(
      new Uint8Array(instanceRef.value.exports.memory.buffer, buffer, length),
    ));
    return length;
  };
  const instance = await WebAssembly.instantiate(module, stubs);
  instanceRef.value = instance;
  assert.equal(instance.exports.api_json_conversions_probe(), 1);
  assert.equal(instance.exports.api_state_callbacks_probe(), 1);
  instance.exports.api_logging_probe();
  assert.equal(logOutput.join(''), '[probe] [lvlInfo] first second\r\n');
});

test('compile hello_nimony with the WASM compiler', async () => {
  const result = await compileHello();
  assert.ok(result.wasm, result.diagnostics);
  const module = await WebAssembly.compile(result.wasm);
  const imports = WebAssembly.Module.imports(module);
  for (const name of ['api-version', 'get-time']) {
    assert.ok(imports.some((entry) => entry.module === 'nev:plugins/core' && entry.name === name),
      `Missing nev:plugins/core.${name}: ${JSON.stringify(imports)}`);
  }
  assert.ok(imports.some((entry) => entry.module === 'nev:plugins/commands' && entry.name === 'define-command'),
    `Missing nev:plugins/commands.define-command: ${JSON.stringify(imports)}`);
  const exports = WebAssembly.Module.exports(module);
  for (const name of ['memory', '_start', 'init_plugin', 'cabi_realloc']) {
    assert.ok(exports.some((entry) => entry.name === name), `Missing export ${name}`);
  }
});

test('compile runCommand with the commands host import', async () => {
  const result = await compileCommandApiProbe();
  assert.ok(result.wasm, result.diagnostics);
  const module = await WebAssembly.compile(result.wasm);
  const imports = WebAssembly.Module.imports(module);
  assert.ok(imports.some((entry) => entry.module === 'nev:plugins/commands' && entry.name === 'run-command'),
    `Missing nev:plugins/commands.run-command: ${JSON.stringify(imports)}`);
});

test('compile settings, session, and registers host imports', async () => {
  const result = await compileSettingsSessionRegistersProbe();
  assert.ok(result.wasm, result.diagnostics);
  const module = await WebAssembly.compile(result.wasm);
  const imports = WebAssembly.Module.imports(module);
  for (const [moduleName, names] of [
    ['nev:plugins/settings', ['get-setting-raw', 'set-setting-raw']],
    ['nev:plugins/session', ['get-session-data', 'set-session-data']],
    ['nev:plugins/registers', [
      'is-replaying-commands', 'is-recording-commands', 'set-register-text',
      'get-register-text', 'start-recording-commands', 'stop-recording-commands',
      'replay-commands',
    ]],
  ]) {
    for (const name of names) {
      assert.ok(imports.some((entry) => entry.module === moduleName && entry.name === name),
        `Missing ${moduleName}.${name}: ${JSON.stringify(imports)}`);
    }
  }
});

test('compile VFS, events, layout, editor, and text-document imports', async () => {
  const result = await compileVfsEventsEditorProbe();
  assert.ok(result.wasm, result.diagnostics);
  const module = await WebAssembly.compile(result.wasm);
  const imports = WebAssembly.Module.imports(module);
  for (const [moduleName, names] of [
    ['nev:plugins/vfs', [
      'read-sync', 'read-rope-sync', 'write-sync', 'write-rope-sync', 'localize',
    ]],
    ['nev:plugins/events', ['listen-event', 'stop-listen-event', 'emit-event']],
    ['nev:plugins/layout', ['show', 'close', 'focus', 'close-active-view']],
    ['nev:plugins/editor', ['active-editor', 'get-document']],
    ['nev:plugins/text-document', ['content', 'path']],
  ]) {
    for (const name of names) {
      assert.ok(imports.some((entry) => entry.module === moduleName && entry.name === name),
        `Missing ${moduleName}.${name}: ${JSON.stringify(imports)}`);
    }
  }
});

test('compile text-editor host imports', async () => {
  const result = await compileTextEditorProbe();
  assert.ok(result.wasm, result.diagnostics);
  const module = await WebAssembly.compile(result.wasm);
  const imports = WebAssembly.Module.imports(module);
  for (const name of [
    'active-text-editor', 'get-document', 'start-transaction', 'insert-text',
    'get-selection', 'set-selection', 'content',
  ]) {
    assert.ok(imports.some((entry) => entry.module === 'nev:plugins/text-editor' && entry.name === name),
      `Missing nev:plugins/text-editor.${name}: ${JSON.stringify(imports)}`);
  }
  for (const name of ['[constructor]rope', '[method]rope.text']) {
    assert.ok(imports.some((entry) => entry.module === 'nev:plugins/types' && entry.name === name),
      `Missing nev:plugins/types.${name}: ${JSON.stringify(imports)}`);
  }
});

test('compile channel host imports', async () => {
  const result = await compileChannelProbe();
  assert.ok(result.wasm, result.diagnostics);
  const module = await WebAssembly.compile(result.wasm);
  const imports = WebAssembly.Module.imports(module);
  for (const name of [
    'new-in-memory-channel', '[method]write-channel.write-string',
    '[method]read-channel.flush-read', '[method]read-channel.read-string',
    '[method]read-channel.listen', '[method]read-channel.wait-read',
    '[method]write-channel.close',
  ]) {
    assert.ok(imports.some((entry) => entry.module === 'nev:plugins/channel' && entry.name === name),
      `Missing nev:plugins/channel.${name}: ${JSON.stringify(imports)}`);
  }
});

test('compile render host imports', async () => {
  const result = await compileRenderProbe();
  assert.ok(result.wasm, result.diagnostics);
  const module = await WebAssembly.compile(result.wasm);
  const imports = WebAssembly.Module.imports(module);
  for (const name of [
    '[resource-drop]render-view', '[constructor]render-view',
    '[static]render-view.from-user-id', '[static]render-view.from-view',
    '[method]render-view.view', '[method]render-view.id',
    '[method]render-view.size', '[method]render-view.key-down',
    '[method]render-view.mouse-pos', '[method]render-view.mouse-down',
    '[method]render-view.scroll-delta', '[method]render-view.set-render-interval',
    '[method]render-view.set-render-commands-raw',
    '[method]render-view.set-render-commands',
    '[method]render-view.set-render-when-inactive',
    '[method]render-view.set-prevent-throttling',
    '[method]render-view.set-user-id', '[method]render-view.get-user-id',
    '[method]render-view.mark-dirty', '[method]render-view.set-render-callback',
    '[method]render-view.set-modes', '[method]render-view.add-mode',
    '[method]render-view.remove-mode', 'create-texture',
    'create-texture-buffer', 'update-texture', 'update-texture-buffer',
    'delete-texture',
  ]) {
    assert.ok(imports.some((entry) => entry.module === 'nev:plugins/render' && entry.name === name),
      `Missing nev:plugins/render.${name}: ${JSON.stringify(imports)}`);
  }
  for (const name of ['[constructor]shared-buffer', '[resource-drop]shared-buffer']) {
    assert.ok(imports.some((entry) => entry.module === 'nev:plugins/types' && entry.name === name),
      `Missing nev:plugins/types.${name}: ${JSON.stringify(imports)}`);
  }
});

test('compile process host imports', async () => {
  const result = await compileProcessProbe();
  assert.ok(result.wasm, result.diagnostics);
  const module = await WebAssembly.compile(result.wasm);
  const imports = WebAssembly.Module.imports(module);
  for (const name of [
    '[resource-drop]process', '[static]process.start',
    '[method]process.stderr', '[method]process.stdout', '[method]process.stdin',
  ]) {
    assert.ok(imports.some((entry) => entry.module === 'nev:plugins/process' && entry.name === name),
      `Missing nev:plugins/process.${name}: ${JSON.stringify(imports)}`);
  }
});
