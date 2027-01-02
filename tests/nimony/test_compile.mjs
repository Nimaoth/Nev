// Compiles and runs the shared cases with the same JS used by the browser worker.
// Run: node --test tests/nimony/test_compile.mjs   (needs nimony-wasm/)
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { loadToolchain, compile, execute } from '../../assets/nimony/nimony.js';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const dist = process.env.NIMONY_WASM_DIR || path.join(root, 'nimony-wasm');
const cases = JSON.parse(fs.readFileSync(path.join(root, 'tests/nimony/cases.json'), 'utf8'));
const read = async (url) => new Uint8Array(fs.readFileSync(url));
const toolchain = await loadToolchain(dist, read);

for (const c of cases) {
  test(c.name, async () => {
    const result = await compile(toolchain, c.files);
    if (c.diagnostics) {
      assert.equal(result.wasm, undefined);
      assert.ok(result.diagnostics.includes(c.diagnostics), result.diagnostics);
      return;
    }

    assert.ok(result.wasm, result.diagnostics);
    const run = await execute(result.wasm);
    assert.equal(run.stdout, c.stdout);
    assert.equal(run.exitCode, c.exitCode);
  });
}

test('nested entry point and package imports', async () => {
  const result = await compile(toolchain, {
    'project/app/main.nim': 'include ../../shared/greeting\nimport helper\nimport std/syncio\necho greet(), value()\n',
    'shared/greeting.nim': 'proc greet(): string = "hello "\n',
    'packages/test/helper.nim': 'proc value*(): string = "package"\n',
  }, { main: 'project/app/main.nim', paths: ['/packages/test'] });
  assert.ok(result.wasm, result.diagnostics);
  const run = await execute(result.wasm);
  assert.equal(run.stdout, 'hello package\n');
});
