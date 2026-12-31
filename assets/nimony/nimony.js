// Loads the Nimony WASI toolchain: verifies every file against manifest.json and
// runs the tools on an in-memory file system. Works in workers and Node.
import { MemoryFs, Wasi } from './wasi.js';

async function fetchBytes(url) {
  const response = await fetch(url);
  if (!response.ok) throw new Error(`Failed to fetch ${url}: ${response.status}`);
  return new Uint8Array(await response.arrayBuffer());
}

async function sha256(data) {
  const digest = await crypto.subtle.digest('SHA-256', data);
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, '0')).join('');
}

export async function loadToolchain(base, fetcher = fetchBytes) {
  const manifest = JSON.parse(new TextDecoder().decode(await fetcher(`${base}/manifest.json`)));
  const files = new Map();
  await Promise.all(
    Object.entries(manifest.files).map(async ([name, info]) => {
      const data = await fetcher(`${base}/${name}`);
      if (data.length !== info.size || (await sha256(data)) !== info.sha256) {
        throw new Error(`Checksum mismatch for ${name}`);
      }
      files.set(name, data);
    }),
  );
  const modules = new Map();
  return {
    version: manifest.version,
    commit: manifest.commit,
    files,
    async module(tool) {
      if (!modules.has(tool)) modules.set(tool, await WebAssembly.compile(files.get(`${tool}.wasm`)));
      return modules.get(tool);
    },
    // Reads the packed stdlib: a JSON size table, a newline, then the raw files.
    async stdlib() {
      const stream = new Blob([files.get('stdlib.pack')]).stream().pipeThrough(new DecompressionStream('gzip'));
      const raw = new Uint8Array(await new Response(stream).arrayBuffer());
      const end = raw.indexOf(10);
      const sizes = JSON.parse(new TextDecoder().decode(raw.subarray(0, end)));
      let offset = end + 1;
      return Object.entries(sizes).map(([name, size]) => {
        const entry = [name, raw.subarray(offset, offset + size)];
        offset += size;
        return entry;
      });
    },
  };
}

// Runs one tool with a fresh Wasi instance on `fs`. Returns the exit code and its output.
export async function runTool(toolchain, tool, args, fs = new MemoryFs()) {
  const decoder = new TextDecoder();
  let output = '';
  const sink = (chunk) => {
    output += decoder.decode(chunk, { stream: true });
  };
  const wasi = new Wasi({ fs, args: [`/nimony/bin/${tool}`, ...args], stdout: sink, stderr: sink });
  const module = await toolchain.module(tool);
  const instance = await WebAssembly.instantiate(module, wasi.importObject(module));
  const code = wasi.start(instance);
  return { code, output };
}

export async function toolchainInfo(base, fetcher) {
  const toolchain = await loadToolchain(base, fetcher);
  const { code, output } = await runTool(toolchain, 'nimsem', ['--version']);
  if (code !== 0) throw new Error(`nimsem --version failed: ${output}`);
  const reported = output.trim().split(/\s+/)[0];
  if (reported !== toolchain.version) {
    throw new Error(`nimsem reports ${reported}, manifest says ${toolchain.version}`);
  }
  return { version: reported, commit: toolchain.commit };
}

const MAIN_ID = 'mai3r4ykk';
const NEED_MODULE = 75; // nimsem asks the host to parse or check an import, then retries

function normalizePath(path) {
  const parts = [];
  for (const part of `/${path}`.split('/')) {
    if (part === '..') parts.pop();
    else if (part && part !== '.') parts.push(part);
  }
  return '/' + parts.join('/');
}

// `files` maps virtual paths to text or bytes. Returns { wasm } or { diagnostics }.
export async function compile(toolchain, files, { main = 'main.nim', paths = [], hostImports = false } = {}) {
  const fs = new MemoryFs();
  for (const [name, data] of await toolchain.stdlib()) fs.writeFile(name, data);
  fs.mkdirp('out');

  const sources = new Map();
  for (const [name, data] of Object.entries(files)) sources.set(normalizePath(name), data);
  const mainPath = normalizePath(main);
  if (!sources.has(mainPath)) return { diagnostics: `Error: the project needs ${main}` };
  for (const [path, data] of sources) fs.writeFile(path.slice(1), data);

  const multiple = sources.size > 1 || mainPath !== '/main.nim';
  const ids = new Map([...sources.keys()].sort().map((p, i) => [p, p === mainPath ? MAIN_ID : `web_${i}`]));
  if (multiple) fs.writeFile('modules.json', JSON.stringify(Object.fromEntries(ids)));

  const diagnostics = [];
  const step = async (tool, args) => {
    const { code, output } = await runTool(toolchain, tool, args, fs);
    if (output) diagnostics.push(output.trimEnd());
    return code;
  };
  const failure = () => ({ diagnostics: diagnostics.join('\n') });

  const flags = '--flags:br';
  const check = ['--base:.', '--cpu:wasm32', '--os:standalone', '--bits:32', '--define:nimNativeAlloc',
    flags, '--nimcache:.', '--stdcachedir:/std', '--path:/', ...paths.map((path) => `--path:${normalizePath(path)}`)];
  const plan = [];
  const stack = [{ id: MAIN_ID, path: mainPath, include: false }];
  while (stack.length) {
    const mod = stack[stack.length - 1];
    const parsed = `${mod.id}.p.nif`;
    if (!fs.exists(parsed)) {
      const args = multiple ? [mod.path, parsed] : [];
      if ((await step('webparse', args)) !== 0) return failure();
    }
    if (mod.include) {
      stack.pop();
      continue;
    }
    const code = await step('nimsem', [...check, 'm', ...(mod.id === MAIN_ID ? ['--isMain'] : []), parsed]);
    if (code === NEED_MODULE && multiple) {
      diagnostics.pop();
      const request = JSON.parse(new TextDecoder().decode(fs.readFile('request.json')));
      const id = ids.get(request.path);
      if (!id) return { diagnostics: `${request.location ?? ''} Error: unknown source path: ${request.path}`.trim() };
      if (stack.some((m) => m.path === request.path)) {
        const cycle = [...stack.map((m) => m.path), request.path].join(' -> ');
        return { diagnostics: `${request.location ?? ''} Error: import cycle: ${cycle}`.trim() };
      }
      fs.walk(fs.root, 'request.json', { parent: true }).dir.children.delete('request.json');
      stack.push({ id, path: request.path, include: request.include });
      continue;
    }
    if (code !== 0) return failure();
    plan.push(mod.id);
    stack.pop();
  }

  for (const id of plan) {
    const args = ['c', '--bits:32', '--cpu:le', '--outdir:out', '--os:Standalone', '--stdcachedir:/std', flags,
      ...(id === MAIN_ID ? ['--isMain'] : []), '--app:console', `${id}.s.nif`];
    if ((await step('shoggoth', args)) !== 0) return failure();
  }
  const entry = `out/${MAIN_ID}.x.nif`;
  const lowered = plan.filter((id) => id !== MAIN_ID).map((id) => `out/${id}.x.nif`);
  const libs = (await toolchain.stdlib()).map(([name]) => name).filter((n) => n.endsWith('.x.nif')).map((n) => n.slice(1));
  if ((await step('shoggoth', ['d', '--bits:32', '--cpu:le', '--outdir:out', entry, ...lowered, ...libs])) !== 0) return failure();
  const linked = await step('jorogumo', ['w', '--plat:standalone', '--plat:wasm32',
    ...(hostImports ? ['--host-imports'] : []), '-o:main.wasm', `out/${MAIN_ID}.c.nif`]);
  if (linked !== 0) return failure();
  return { wasm: fs.readFile('main.wasm').slice(), diagnostics: diagnostics.join('\n') };
}

// Runs a compiled module. The program only imports env.nim_write and env.nim_exit.
export async function execute(wasm, { onWrite } = {}) {
  const decoder = new TextDecoder();
  const result = { stdout: '', stderr: '', exitCode: 0 };
  const exit = new Error('exit');
  let instance;
  instance = await WebAssembly.instantiate(await WebAssembly.compile(wasm), {
    env: {
      nim_write(fd, buf, len) {
        if (fd !== 1 && fd !== 2) return -1;
        const text = decoder.decode(new Uint8Array(instance.exports.memory.buffer, buf, len));
        result[fd === 1 ? 'stdout' : 'stderr'] += text;
        onWrite?.(fd, text);
        return len;
      },
      nim_exit(status) {
        result.exitCode = status;
        throw exit;
      },
    },
  });
  try {
    instance.exports._start();
  } catch (e) {
    if (e !== exit) throw e;
  }
  return result;
}
