// Compile hello_nimony with the WASM toolchain, without loading it as a plugin.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { compile, loadToolchain } from '../assets/nimony/nimony.js';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const main = 'plugins/hello_nimony/hello_nimony.nim';
const witRoot = 'deps/nimwasmtime/src';

async function compilePlugin(main) {
  const files = {};
  const add = (name, virtualName = name) => {
    files[virtualName] = fs.readFileSync(path.join(root, name));
  };
  add(main);
  for (const name of fs.readdirSync(path.join(root, 'plugin_api_nimony'))) {
    if (name.endsWith('.nim')) add(`plugin_api_nimony/${name}`);
  }
  for (const name of ['wit_types.nim', 'wit_runtime.nim', 'wit_runtime_exports.nim']) {
    add(`${witRoot}/${name}`, `packages/wit/${name}`);
  }
  const read = async (name) => new Uint8Array(fs.readFileSync(name));
  const toolchain = await loadToolchain(
    process.env.NIMONY_WASM_DIR || path.join(root, 'build', 'nimony-hello', 'toolchain'), read,
  );
  return compile(toolchain, files, { main, paths: ['/packages/wit'], hostImports: true });
}

export async function compileHello() {
  return compilePlugin(main);
}

export async function compileCommandApiProbe() {
  return compilePlugin('tests/nimony/command_api_probe.nim');
}

export async function compileSettingsSessionRegistersProbe() {
  return compilePlugin('tests/nimony/settings_session_registers_probe.nim');
}

export async function compileVfsEventsEditorProbe() {
  return compilePlugin('tests/nimony/vfs_events_editor_probe.nim');
}

export async function compileTextEditorProbe() {
  return compilePlugin('tests/nimony/text_editor_probe.nim');
}

export async function compileChannelProbe() {
  return compilePlugin('tests/nimony/channel_probe.nim');
}

export async function compileRenderProbe() {
  return compilePlugin('tests/nimony/render_probe.nim');
}

export async function compileProcessProbe() {
  return compilePlugin('tests/nimony/process_probe.nim');
}

export async function compileApiConvenienceProbe() {
  return compilePlugin('tests/nimony/api_convenience_probe.nim');
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const result = await compileHello();
  if (result.diagnostics) console.error(result.diagnostics);
  if (!result.wasm) process.exitCode = 1;
  else {
    const output = path.join(root, 'build', 'nimony-hello', 'hello_nimony.wasm');
    fs.mkdirSync(path.dirname(output), { recursive: true });
    fs.writeFileSync(output, result.wasm);
    console.log(`Wrote ${output}`);
  }
}
