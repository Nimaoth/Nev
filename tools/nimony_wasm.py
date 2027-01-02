"""Build Nimony's compiler tools as standalone WASI modules and pack its stdlib.

Usage: python tools/nimony_wasm.py [--src C:/dev/nimony] [--allow-unpinned]

Needs nim, a C compiler for the native host tools, and zig on PATH (it provides
clang and wasi-libc for wasm32-wasi). Output goes to nimony-wasm/.
"""

import argparse
import gzip
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ASSETS = ROOT / 'tools' / 'nimony_wasm'
# Outside the repo so Nim does not pick up the repository's nim.cfg.
BUILD = Path(os.environ.get('NIMONY_WASM_BUILD', Path(tempfile.gettempdir()) / 'nev-nimony-wasm'))
SOURCE = BUILD / 'nimony-src'
BIN = SOURCE / 'bin'
OUT = ROOT / 'nimony-wasm'
EXE = '.exe' if os.name == 'nt' else ''
TOOLS = ['nifler/webparse', 'nimony/nimsem', 'lengc/shoggoth/shoggoth', 'jorogumo/jorogumo', 'lengc/lengc']
NATIVE_TOOLS = ['nifmake/nifmake', 'nimony/nimony', 'nifler/nifler', 'nimony/nimsem', 'lengc/shoggoth/shoggoth', 'jorogumo/jorogumo']
IMPORTS = (
    'syncio, strutils, math, algorithm, options, tables, sequtils, sets, unicode, '
    'json, parsejson, streams, parseutils, assertions, formatfloat, typetraits, opt'
)
MAX_MEMORY = 1 << 30


def run(*args, cwd=None, env=None, **opts):
    args = [str(a) for a in args]
    return subprocess.run(args, cwd=cwd, env=env, check=True, **opts)


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def pack(files, dest):
    # A size table followed by the raw files, gzipped without a timestamp.
    sizes = {name: len(data) for name, data in files.items()}
    data = json.dumps(sizes).encode() + b'\n' + b''.join(files.values())
    dest.write_bytes(gzip.compress(data, mtime=0))


def replace_once(path, old, new, what):
    text = path.read_text(encoding='utf-8')
    if text.count(old) != 1:
        raise SystemExit(f'Recheck {what} in {path.name}')
    path.write_text(text.replace(old, new), encoding='utf-8', newline='\n')


def prepare_sources(src, allow_unpinned):
    commit, expected = (ASSETS / 'nimony.pin').read_text().split()
    head = subprocess.check_output(['git', '-C', src, 'rev-parse', 'HEAD'], text=True).strip()
    if head != commit and not allow_unpinned:
        raise SystemExit(f'{src} is at {head}, pinned commit is {commit} (use --allow-unpinned)')
    BUILD.mkdir(parents=True, exist_ok=True)
    archive = BUILD / 'nimony-src.tar'
    run('git', '-C', src, 'archive', '--format=tar', '-o', archive, 'HEAD')
    shutil.rmtree(SOURCE, ignore_errors=True)
    SOURCE.mkdir(parents=True)
    BIN.mkdir()
    with tarfile.open(archive) as tar:
        tar.extractall(SOURCE)
    # The parser is not tracked upstream. Take it from a built checkout, otherwise fetch the pinned one.
    parser = SOURCE / 'src/nifler/nimparser/parser.nim'
    if not parser.exists():
        local = Path(src) / 'src/nifler/nimparser/parser.nim'
        if local.exists():
            shutil.copy(local, parser)
        else:
            pin = (parser.parent / 'upstream.commit').read_text().split()[0]
            url = f'https://raw.githubusercontent.com/nim-lang/Nim/{pin}/compiler/parser.nim'
            with urllib.request.urlopen(url, timeout=60) as response:
                parser.write_bytes(response.read())

    # NIF line-info treats unescaped spaces in toolchain paths as delimiters.
    replace_once(
        SOURCE / 'src/lib/nifbuilder.nim',
        'for c in file:\n      if c.needsEscape:',
        "for c in file:\n      if c == ' ' or c.needsEscape:",
        'NIF line-info escaping',
    )
    bif = SOURCE / 'src/lib/bif.nim'
    text = bif.read_text(encoding='utf-8')
    if 'let be = byteSwap(x)' in text:
        fallback = (
            'when not declared(byteSwap):\n'
            '  from std/endians import swapEndian64\n'
            '  func byteSwap(v: uint64): uint64 {.inline.} =\n'
            "    result = 0'u64\n"
            '    swapEndian64(addr result, addr v)\n\n'
        )
        replace_once(bif, 'func rVarint(r: var BifReader): uint64 =', fallback + 'func rVarint(r: var BifReader): uint64 =', 'byteSwap')
    # The upstream memory ceiling (2 GiB) is one past high(int) on wasm32.
    replace_once(
        SOURCE / 'src/jorogumo/jorogumo.nim',
        'MaxMemBytes = 2 * 1024 * 1024 * 1024',
        'MaxMemBytes = high(int32)',
        'wasm32 memory limit',
    )
    replace_once(
        SOURCE / 'lib/std/json.nim',
        '  if opts.typeFieldName.len > 0:\n'
        '    t.buf.buildTree JKKv.tagId:\n'
        '      t.buf.addStrLit opts.typeFieldName\n'
        '      t.buf.addStrLit typeKey($O)\n',
        '  when not defined(nimony):\n'
        '    if opts.typeFieldName.len > 0:\n'
        '      t.buf.buildTree JKKv.tagId:\n'
        '        t.buf.addStrLit opts.typeFieldName\n'
        '        t.buf.addStrLit typeKey($O)\n',
        'JSON type-field plugin',
    )
    # The plugin API uses the default JSON options; this optional discriminator needs a compiler plugin.
    replace_once(
        SOURCE / 'lib/std/json.nim',
        '''func fromJson*[T: SomeInteger](c: var JsonNode; t: typedesc[T]; opts: var JsonOptions): T {.raises.} =
  ## A value outside `T`'s range raises instead of wrapping around.
  case rawKind(c)
  of IntLit:
    let v = intVal(c)
    when T is SomeUnsignedInt:
      if v < 0: fail(opts, "out of range for ", $T)
      let u = uint64(v)
      if u < uint64(low(T)) or u > uint64(high(T)): fail(opts, "out of range for ", $T)
      result = T(u)
    else:
      if v < int64(low(T)) or v > int64(high(T)): fail(opts, "out of range for ", $T)
      result = T(v)
  of UIntLit:
    let u = uintVal(c)
    when T is SomeUnsignedInt:
      if u < uint64(low(T)) or u > uint64(high(T)): fail(opts, "out of range for ", $T)
      result = T(u)
    elif int64(high(T)) < 0:
      fail(opts, "out of range for ", $T)
    else:
      if u > uint64(high(T)): fail(opts, "out of range for ", $T)
      let v = int64(u)
      if v < int64(low(T)): fail(opts, "out of range for ", $T)
      result = T(v)
  else:
    expect(opts, c, "int")
  c.inc
''',
        '''func fromJson*[T: SomeInteger](c: var JsonNode; t: typedesc[T]; opts: var JsonOptions): T {.raises.} =
  ## A value outside `T`'s range raises instead of wrapping around.
  case rawKind(c)
  of IntLit:
    let v = intVal(c)
    when T is SomeUnsignedInt:
      if v < 0: fail(opts, "out of range for integer")
      let u = uint64(v)
      when T is uint8:
        if u > 255'u64: fail(opts, "out of range for integer")
      elif T is uint16:
        if u > 65535'u64: fail(opts, "out of range for integer")
      elif T is uint32 or T is uint:
        when sizeof(T) == 4:
          if u > 4294967295'u64: fail(opts, "out of range for integer")
      result = T(u)
    else:
      when T is int8:
        if v < -128 or v > 127: fail(opts, "out of range for integer")
      elif T is int16:
        if v < -32768 or v > 32767: fail(opts, "out of range for integer")
      elif T is int32:
        if v < -2147483648'i64 or v > 2147483647'i64: fail(opts, "out of range for integer")
      elif T is int:
        when sizeof(T) == 4:
          if v < -2147483648'i64 or v > 2147483647'i64: fail(opts, "out of range for integer")
      result = T(v)
  of UIntLit:
    let u = uintVal(c)
    when T is SomeUnsignedInt:
      when T is uint8:
        if u > 255'u64: fail(opts, "out of range for integer")
      elif T is uint16:
        if u > 65535'u64: fail(opts, "out of range for integer")
      elif T is uint32 or T is uint:
        when sizeof(T) == 4:
          if u > 4294967295'u64: fail(opts, "out of range for integer")
      result = T(u)
    else:
      when T is int8:
        if u > 127'u64: fail(opts, "out of range for integer")
      elif T is int16:
        if u > 32767'u64: fail(opts, "out of range for integer")
      elif T is int32:
        if u > 2147483647'u64: fail(opts, "out of range for integer")
      elif T is int:
        when sizeof(T) == 4:
          if u > 2147483647'u64: fail(opts, "out of range for integer")
        else:
          if u > 9223372036854775807'u64: fail(opts, "out of range for integer")
      elif T is int64:
        if u > 9223372036854775807'u64: fail(opts, "out of range for integer")
      let v = int64(u)
      result = T(v)
  else:
    expect(opts, c, "int")
  c.inc
''',
        'JSON integer range plugin',
    )
    # A host import named `namespace:package/interface.name` (the Nev plugin ABI) is imported from the
    # module `namespace:package/interface` instead of `env`.
    wasmrender = SOURCE / 'src/web/wasmrender.nim'
    replace_once(
        wasmrender,
        'proc renderWasm*(tree: var TokenBuf; m: WebModule; stackBytes: int;',
        'proc splitHostImport(name: string): (string, string) =\n'
        '  var dot = -1\n'
        '  for i, c in name:\n'
        "    if c == '.':\n"
        '      dot = i\n'
        '      break\n'
        '  if dot > 0 and \':\' in name.substr(0, dot - 1):\n'
        '    result = (name.substr(0, dot - 1), name.substr(dot + 1))\n'
        '  else:\n'
        '    result = ("env", name)\n\n'
        'proc renderWasm*(tree: var TokenBuf; m: WebModule; stackBytes: int;',
        'host import module split',
    )
    replace_once(
        wasmrender,
        '    r.funcIdx[id imp.name] = r.wm.addImportFunc("env", imp.name,\n'
        '                                                r.wm.addFuncType(ps, rs))',
        '    let (impModule, impName) = splitHostImport(imp.name)\n'
        '    r.funcIdx[id imp.name] = r.wm.addImportFunc(impModule, impName,\n'
        '                                                r.wm.addFuncType(ps, rs))',
        'host import module split',
    )
    return commit, expected


def build_native():
    for tool in NATIVE_TOOLS:
        name = Path(tool).name
        run(
            'nim', 'c', '--skipUserCfg', '--hints:off', '-d:release', '--opt:none', '--parallelBuild:4',
            f'--nimcache:{BUILD}/native/{name}', f'--out:{BIN / name}{EXE}', f'src/{tool}.nim',
            cwd=SOURCE,
        )


def relocate(prefix):
    # Keep every length: the prefix becomes /nimony plus slashes, and the
    # separators after it (\5C or \) become slashes too.
    def sub(match):
        tail = match.group()[len(prefix):].replace(b'\\5C', b'///').replace(b'\\', b'/')
        return b'/nimony'.ljust(len(prefix), b'/') + tail
    return sub

def prepare_library(dest):
    env = dict(os.environ, PATH=str(BIN) + os.pathsep + os.environ['PATH'])
    (SOURCE / 'main.nim').write_text(f'import std/[{IMPORTS}]\necho 0\n')
    # The inarray plugin needs a native host; the stdlib falls back to openArray.
    run(
        BIN / ('nimony' + EXE), 'w', '-d:nimonyPlugin', '--stdcache:stdcache', '--nimcache:cache',
        '-o:unused.wasm', 'main.nim', cwd=SOURCE, env=env,
    )
    version = subprocess.check_output(
        [BIN / ('nimony' + EXE), '--version'], stderr=subprocess.STDOUT, text=True
    ).split()[0]
    # .s.nif indexes contain byte offsets, so relocate the absolute build prefix
    # without changing any length. Paths may be spelled with either separator.
    root = str(SOURCE)
    # NIF line-info escapes space, colon and backslash as \20, \3A and \5C.
    escapes = {' ': '\\20', ':': '\\3A', '\\': '\\5C'}
    spellings = set()
    for base in (root, root.replace('\\', '/')):
        for mask in range(1 << len(escapes)):
            active = {c: code for bit, (c, code) in enumerate(escapes.items()) if mask >> bit & 1}
            spellings.add(''.join(active.get(c, c) for c in base))
    prefixes = [s.encode() for s in sorted(spellings, key=len, reverse=True)]
    files = {}
    for path in sorted((SOURCE / 'stdcache').rglob('*.nif')):
        if path.name.endswith(('.s.nif', '.s.idx.nif', '.x.nif')):
            data = path.read_bytes()
            for original in prefixes:
                data = re.sub(re.escape(original) + rb'[\w.\-/\\]*', relocate(original), data)
            files['/std/' + path.name] = data
    for path in sorted((SOURCE / 'lib').rglob('*.nim')):
        files['/nimony/' + path.relative_to(SOURCE).as_posix()] = path.read_bytes()
    pack(files, dest)
    return version, len(files)


def prepare_bridge():
    # Install the hooks only after the native stdlib build.
    src = SOURCE / 'src'
    shutil.copy(ASSETS / 'webparse.nim', src / 'nifler')
    shutil.copy(ASSETS / 'webpaths.nim', src / 'nimony')

    def replace(name, start, replacement, end=None, count=1):
        path = src / f'{name}.nim'
        text = path.read_text(encoding='utf-8')
        if text.count(start) != count or (
            end and (text.count(end) != 1 or text.index(start) >= text.index(end))
        ):
            raise SystemExit(f'Recheck Nimony bridge in {path.name} at {start}')
        if end:
            start = text[text.index(start) : text.index(end)]
        path.write_text(text.replace(start, replacement), encoding='utf-8', newline='\n')

    replace('nimony/semos', 'proc moduleSuffix*(', 'include webpaths\n\nproc moduleSuffix*(')
    replace('nimony/semos', 'result = modnames.moduleSuffix(f, config.paths)', 'result = webModuleSuffix(f)')
    replace('nimony/semos', 'proc resolveFile*(', '', 'type\n  ImportedFilename* = object')
    replace(
        'nimony/semos',
        'proc ensureParsed(',
        'proc ensureParsed(nimFile: string; config: NifConfig): string =\n'
        '  webInput(nimFile, moduleSuffix(nimFile, config), true)\n\n',
        'proc loadDepsFile*(',
    )
    resolve = 'resolveFile(c.g.config.paths, origin, f1.path'
    replace('nimony/semimport', resolve + ')', resolve + ', info)', count=2)
    replace(
        'nimony/semimport',
        'resolveFile(c.g.config.paths, getFile(info), c.g.config.expandMM(f1.path))',
        'resolveInclude(c.g.config.paths, getFile(info), c.g.config.expandMM(f1.path), info)',
    )
    imported = '  if not c.processedModules.contains(suffix):\n    c.meta.importedFiles.add f2\n'
    replace(
        'nimony/semimport',
        imported,
        '  webImport(f2, suffix, f1, info)\n' + imported,
        '    result = identToSym(c, moduleName, ModuleY)',
    )
    replace('nimony/sempragmas', 'dest.addStrLit(path, pathInfo)', 'webPluginError(pool.strings[path], pathInfo)', count=2)


def zig_wrapper():
    zig = shutil.which('zig')
    if not zig:
        raise SystemExit('zig not found; it provides clang and wasi-libc for wasm32-wasi')
    wrapper = BUILD / ('zigcc.cmd' if os.name == 'nt' else 'zigcc.sh')
    if os.name == 'nt':
        wrapper.write_text(f'@echo off\r\n"{zig}" cc -target wasm32-wasi %*\r\n')
    else:
        wrapper.write_text(f'#!/bin/sh\nexec "{zig}" cc -target wasm32-wasi "$@"\n')
        wrapper.chmod(0o755)
    return str(wrapper).replace('\\', '/')


def compile_wasm(tool, dest, cc):
    src = SOURCE / 'src' / (tool + '.nim')
    cache = BUILD / 'wasm' / dest.stem
    cache.mkdir(parents=True, exist_ok=True)
    emulated = ['signal', 'mman', 'process-clocks', 'getpid']
    run(
        'nim', 'c', '--skipUserCfg', '--hints:off', '-d:release', '-d:useMalloc', '--opt:none', '--mm:arc',
        '--threads:off', '--os:linux', '--cpu:wasm32', '--cc:clang', f'--clang.exe:{cc}',
        f'--clang.linkerexe:{cc}', '--clang.options.linker:-Oz', '--parallelBuild:4', '--passC:-Oz',
        f'--passC:-include{(ASSETS / "wasi_compat.h").as_posix()}',
        *[f'--passC:-D_WASI_EMULATED_{n.upper().replace("-", "_")}' for n in emulated],
        *[f'--passL:-lwasi-emulated-{n}' for n in emulated],
        '--passL:-Wl,--initial-memory=33554432',
        f'--passL:-Wl,--max-memory={MAX_MEMORY}',
        '--passL:-Wl,-z,stack-size=8388608',
        f'--compile:{(ASSETS / "no_spawn_wasi.c").as_posix()}',
        f'--nimcache:{cache}', f'--out:{dest}', src,
        cwd=src.parent,
    )

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--src', default=os.environ.get('NIMONY_SRC', 'C:/dev/nimony'))
    parser.add_argument('--allow-unpinned', action='store_true')
    parser.add_argument('--skip-wasm', action='store_true')
    parser.add_argument('--native-only', action='store_true', help='stop after building the patched native tools')
    parser.add_argument('--out', type=Path, default=OUT, help='output directory for the WASM toolchain')
    args = parser.parse_args()

    commit, expected = prepare_sources(args.src, args.allow_unpinned)
    build_native()
    if args.native_only:
        return
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    stdlib = out / 'stdlib.pack'
    version, count = prepare_library(stdlib)
    if version != expected and not args.allow_unpinned:
        raise SystemExit(f'Nimony reports {version}, pin says {expected}')
    prepare_bridge()
    shutil.copy(SOURCE / 'license.txt', out / 'license.txt')
    files = [stdlib.name]
    cc = None if args.skip_wasm else zig_wrapper()
    if not args.skip_wasm:
        for tool in TOOLS:
            name = Path(tool).name + '.wasm'
            compile_wasm(tool, out / name, cc)
            files.append(name)
    manifest = {
        'commit': commit,
        'version': version,
        'stdlibEntries': count,
        'files': {n: {'size': (out / n).stat().st_size, 'sha256': sha256(out / n)} for n in files},
    }
    (out / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
    print(json.dumps(manifest, indent=2))


if __name__ == '__main__':
    sys.exit(main())
