// Worker entry. Start a fresh worker per job and terminate it afterwards.
import { toolchainInfo, loadToolchain, compile, execute } from './nimony.js';

const base = new URL('.', import.meta.url).href.replace(/\/$/, '');

self.onmessage = async ({ data }) => {
  try {
    if (data.type === 'version') {
      self.postMessage({ type: 'version', ...(await toolchainInfo(base)) });
    } else if (data.type === 'compile') {
      const result = await compile(await loadToolchain(base), data.files, data.options);
      self.postMessage({ type: 'compile', ...result }, result.wasm ? [result.wasm.buffer] : []);
    } else if (data.type === 'run') {
      self.postMessage({ type: 'run', ...(await execute(data.wasm)) });
    } else {
      throw new Error(`Unknown request ${data.type}`);
    }
  } catch (e) {
    self.postMessage({ type: 'error', message: String(e?.message ?? e) });
  }
};
