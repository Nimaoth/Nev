// Runs a request in a fresh worker and terminates the worker afterwards.
export function nimonyJob(request, base = new URL('.', import.meta.url).href) {
  return new Promise((resolve, reject) => {
    const worker = new Worker(new URL('worker.js', base), { type: 'module' });
    worker.onmessage = ({ data }) => {
      worker.terminate();
      if (data.type === 'error') reject(new Error(data.message));
      else resolve(data);
    };
    worker.onerror = (e) => {
      worker.terminate();
      reject(new Error(e.message || 'Nimony worker failed'));
    };
    worker.postMessage(request);
  });
}

export const nimonyVersion = (base) => nimonyJob({ type: 'version' }, base);
// files: { "main.nim": "...", "util.nim": "..." } -> { wasm: Uint8Array } or { diagnostics }
export const nimonyCompile = (files, base, options) => nimonyJob({ type: 'compile', files, options }, base);
export const nimonyRun = (wasm, base) => nimonyJob({ type: 'run', wasm }, base);
