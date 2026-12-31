// Bridge to the Nimony worker (assets/nimony/client.js). The worker runs outside this module, so
// requests go through the main thread and the answer comes back through nev_nimony_done.
#include <emscripten.h>
#include <stdlib.h>
#include <stddef.h>
#include <stdint.h>

extern void nevNimonyDone(int id, char *json, unsigned char *wasm, size_t wasmLen);

EMSCRIPTEN_KEEPALIVE void *nev_nimony_alloc(size_t size) { return malloc(size); }

EMSCRIPTEN_KEEPALIVE void nev_nimony_done(int id, char *json, unsigned char *wasm, size_t wasmLen) {
  nevNimonyDone(id, json, wasm, wasmLen);
  free(json);
  free(wasm);
}

// kind: 0 version, 1 compile (json has the files), 2 run (data is the wasm module).
EM_JS(void, nev_nimony_start, (int id, int kind, const char *json, const unsigned char *data, size_t dataLen), {
    const request = JSON.parse(UTF8ToString(json));
    const input = dataLen ? HEAPU8.slice(data, data + dataLen) : null;
    const finish = (reply, wasm) => {
      const text = JSON.stringify(reply);
      const size = lengthBytesUTF8(text) + 1;
      const textPtr = _nev_nimony_alloc(size);
      stringToUTF8(text, textPtr, size);
      let wasmPtr = 0, wasmLen = 0;
      if (wasm) {
        wasmLen = wasm.length;
        wasmPtr = _nev_nimony_alloc(wasmLen);
        HEAPU8.set(wasm, wasmPtr);
      }
      _nev_nimony_done(id, textPtr, wasmPtr, wasmLen);
    };
    import(new URL('nimony/client.js', document.baseURI).href).then(async (client) => {
      try {
        if (kind === 0) finish({ version: (await client.nimonyVersion()).version });
        else if (kind === 1) {
          const result = await client.nimonyCompile(request.files, undefined, request.options);
          finish({ ok: !!result.wasm, diagnostics: result.diagnostics ?? '' }, result.wasm);
        } else finish(await client.nimonyRun(input));
      } catch (e) {
        finish({ error: String((e && e.message) || e) });
      }
    }, (e) => finish({ error: 'Failed to load the Nimony worker: ' + e }));
});
