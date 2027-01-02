// Drives the nimony-wasm tools under node:wasi (stand-in for wasmtime) to compile a
// Nim program to wasm and run it. Usage: node tools/nimony_wasm_check.mjs
import { WASI } from 'node:wasi';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import zlib from 'node:zlib';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const dist = path.join(root, 'nimony-wasm');
const manifest = JSON.parse(fs.readFileSync(path.join(dist, 'manifest.json'), 'utf8'));

function load(name) {
  const data = fs.readFileSync(path.join(dist, name));
  const digest = crypto.createHash('sha256').update(data).digest('hex');
  if (digest !== manifest.files[name].sha256) throw new Error(`Checksum mismatch for ${name}`);
  return data;
}

function unpack(data) {
  const raw = zlib.gunzipSync(data);
  const end = raw.indexOf(10);
  const sizes = JSON.parse(raw.subarray(0, end).toString());
  let offset = end + 1;
  const files = [];
  for (const [name, size] of Object.entries(sizes)) {
    files.push([name, raw.subarray(offset, offset + size)]);
    offset += size;
  }
  return files;
}

const modules = new Map();
async function tool(name) {
  if (!modules.has(name)) modules.set(name, await WebAssembly.compile(load(name + '.wasm')));
  return modules.get(name);
}

async function run(name, args, dir) {
  const output = [];
  const log = fs.openSync(path.join(dir, '.log'), 'w');
  const wasi = new WASI({
    version: 'preview1',
    args: ['/nimony/bin/' + name, ...args],
    env: {},
    preopens: { '/': dir },
    returnOnExit: true,
    stdout: log,
    stderr: log,
  });
  const instance = await WebAssembly.instantiate(await tool(name), wasi.getImportObject());
  const code = wasi.start(instance);
  fs.closeSync(log);
  const text = fs.readFileSync(path.join(dir, '.log'), 'utf8');
  return { code, text };
}

export function version() {
  return manifest.version;
}

export async function compile(source) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'nimony-wasm-'));
  try {
    const std = unpack(load('stdlib.pack'));
    for (const [file, data] of std) {
      const dest = path.join(dir, file);
      fs.mkdirSync(path.dirname(dest), { recursive: true });
      fs.writeFileSync(dest, data);
    }
    fs.writeFileSync(path.join(dir, 'main.nim'), source);
    fs.mkdirSync(path.join(dir, 'out'));
    const id = 'mai3r4ykk';
    const step = async (name, args) => {
      const r = await run(name, args, dir);
      if (r.code !== 0) return { diagnostics: r.text || `${name} exited with ${r.code}` };
      return null;
    };
    const flags = '--flags:br';
    const check = ['--base:.', '--cpu:wasm32', '--os:standalone', '--bits:32', '--define:nimNativeAlloc',
      flags, '--nimcache:.', '--stdcachedir:/std'];
    let failed =
      (await step('webparse', [])) ||
      (await step('nimsem', [...check, 'm', '--isMain', `${id}.p.nif`])) ||
      (await step('shoggoth', ['c', '--bits:32', '--cpu:le', '--outdir:out', '--os:Standalone',
        '--stdcachedir:/std', flags, '--isMain', '--app:console', `${id}.s.nif`]));
    if (failed) return failed;
    const libs = std.filter(([f]) => f.endsWith('.x.nif')).map(([f]) => f.slice(1));
    failed =
      (await step('shoggoth', ['d', '--bits:32', '--cpu:le', '--outdir:out', `out/${id}.x.nif`, ...libs])) ||
      (await step('jorogumo', ['w', '--plat:standalone', '--plat:wasm32', '-o:main.wasm', `out/${id}.c.nif`]));
    if (failed) return failed;
    return { wasm: fs.readFileSync(path.join(dir, 'main.wasm')) };
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

export async function execute(wasm) {
  let stdout = '';
  let code = 0;
  const exit = new Error('exit');
  let instance;
  const decoder = new TextDecoder();
  const module = await WebAssembly.compile(wasm);
  instance = await WebAssembly.instantiate(module, {
    env: {
      nim_write(fd, buf, len) {
        if (fd !== 1 && fd !== 2) return -1;
        if (fd === 1) stdout += decoder.decode(new Uint8Array(instance.exports.memory.buffer, buf, len));
        return len;
      },
      nim_exit(status) {
        code = status;
        throw exit;
      },
    },
  });
  try {
    instance.exports._start();
  } catch (e) {
    if (e !== exit) throw e;
  }
  return { stdout, code };
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  console.log('nimony', version());
  const first = await compile('import std/syncio\necho 0\n');
  if (!first.wasm) {
    console.error(first.diagnostics);
    process.exit(1);
  }
  const second = await compile('import std/syncio\necho 0\n');
  const same = Buffer.compare(first.wasm, second.wasm) === 0;
  const result = await execute(first.wasm);
  console.log('stdout:', JSON.stringify(result.stdout), 'exit:', result.code, 'deterministic:', same);
  process.exit(result.stdout === '0\n' && result.code === 0 && same ? 0 : 1);
}
