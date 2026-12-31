// Minimal in-memory WASI preview1 host for the Nimony tools. It runs in browsers,
// workers and Node, and implements exactly what the compilers use: one preopened
// root directory, regular files, directories and the standard streams.

const ESUCCESS = 0, EBADF = 8, EEXIST = 20, EINVAL = 28, EISDIR = 31, ENOENT = 44, ENOSYS = 52,
  ENOTDIR = 54, ENOTEMPTY = 55, ESPIPE = 70;
const DIR = 3, FILE = 4;
const OFLAGS_CREAT = 1, OFLAGS_DIRECTORY = 2, OFLAGS_EXCL = 4, OFLAGS_TRUNC = 8;
const FDFLAGS_APPEND = 1;

export class ExitError extends Error {
  constructor(code) {
    super(`exit ${code}`);
    this.code = code;
  }
}

class FsError extends Error {
  constructor(errno) {
    super(`errno ${errno}`);
    this.errno = errno;
  }
}

let nextInode = 1n;
const dirNode = () => ({ type: DIR, children: new Map(), ino: nextInode++, mtime: 0n });
const fileNode = (data = new Uint8Array(0)) => ({ type: FILE, data, size: data.length, ino: nextInode++, mtime: 0n });

export class MemoryFs {
  constructor() {
    this.root = dirNode();
  }

  // Walks a relative path below `start`. Returns the node, or the parent plus the last name.
  walk(start, path, { parent = false } = {}) {
    const parts = path.split('/').filter((p) => p && p !== '.');
    const stack = [start];
    for (let i = 0; i < parts.length; i++) {
      const last = i === parts.length - 1;
      const dir = stack[stack.length - 1];
      if (parts[i] === '..') {
        if (stack.length > 1) stack.pop();
        if (last && parent) return { dir: stack[stack.length - 1], name: null };
        continue;
      }
      if (dir.type !== DIR) throw new FsError(ENOTDIR);
      if (last && parent) return { dir, name: parts[i] };
      const next = dir.children.get(parts[i]);
      if (!next) throw new FsError(ENOENT);
      stack.push(next);
    }
    if (parent) return { dir: stack[stack.length - 1], name: null };
    return stack[stack.length - 1];
  }

  mkdirp(path) {
    let dir = this.root;
    for (const part of path.split('/').filter(Boolean)) {
      let next = dir.children.get(part);
      if (!next) {
        next = dirNode();
        dir.children.set(part, next);
      }
      dir = next;
    }
    return dir;
  }

  writeFile(path, data) {
    const parts = path.split('/').filter(Boolean);
    const name = parts.pop();
    const dir = this.mkdirp(parts.join('/'));
    dir.children.set(name, fileNode(typeof data === 'string' ? new TextEncoder().encode(data) : data));
  }

  readFile(path) {
    const node = this.walk(this.root, path);
    if (node.type !== FILE) throw new FsError(EISDIR);
    return node.data.subarray(0, node.size);
  }

  exists(path) {
    try {
      this.walk(this.root, path);
      return true;
    } catch {
      return false;
    }
  }

  list(path) {
    const node = this.walk(this.root, path);
    return [...node.children.keys()];
  }
}

function grow(node, size) {
  if (size <= node.data.length) return;
  const data = new Uint8Array(Math.max(size, node.data.length * 2, 64));
  data.set(node.data.subarray(0, node.size));
  node.data = data;
}

export class Wasi {
  constructor({ fs, args = [], env = [], stdout = () => {}, stderr = () => {} }) {
    this.fs = fs;
    this.args = args;
    this.env = env;
    this.sinks = { 1: stdout, 2: stderr };
    // fd 0..2 are streams, fd 3 is the preopened root.
    this.fds = new Map([[3, { node: fs.root, preopen: true }]]);
    this.nextFd = 4;
    this.memory = null;
    this.encoder = new TextEncoder();
    this.decoder = new TextDecoder();
  }

  view() {
    return new DataView(this.memory.buffer);
  }

  bytes() {
    return new Uint8Array(this.memory.buffer);
  }

  string(ptr, len) {
    return this.decoder.decode(this.bytes().subarray(ptr, ptr + len));
  }

  // Returns the exit code of the command.
  start(instance) {
    this.memory = instance.exports.memory;
    try {
      instance.exports._start();
      return 0;
    } catch (e) {
      if (e instanceof ExitError) return e.code;
      throw e;
    }
  }

  importObject(module) {
    const impl = this.functions();
    const wasi = {};
    for (const { module: m, name } of WebAssembly.Module.imports(module)) {
      if (m !== 'wasi_snapshot_preview1') throw new Error(`Unsupported import ${m}.${name}`);
      wasi[name] = impl[name] ?? (() => ENOSYS);
    }
    return { wasi_snapshot_preview1: wasi };
  }

  guard(fn) {
    return (...args) => {
      try {
        return fn(...args) ?? ESUCCESS;
      } catch (e) {
        if (e instanceof FsError) return e.errno;
        throw e;
      }
    };
  }

  entry(fd) {
    const e = this.fds.get(fd);
    if (!e) throw new FsError(EBADF);
    return e;
  }

  stat(node, ptr) {
    const v = this.view();
    v.setBigUint64(ptr, 0n, true);
    v.setBigUint64(ptr + 8, node.ino, true);
    v.setUint8(ptr + 16, node.type);
    v.setBigUint64(ptr + 24, 1n, true);
    v.setBigUint64(ptr + 32, BigInt(node.type === FILE ? node.size : 0), true);
    v.setBigUint64(ptr + 40, node.mtime, true);
    v.setBigUint64(ptr + 48, node.mtime, true);
    v.setBigUint64(ptr + 56, node.mtime, true);
  }

  gather(iovs, count, each) {
    const v = this.view();
    let total = 0;
    for (let i = 0; i < count; i++) {
      const buf = v.getUint32(iovs + i * 8, true);
      const len = v.getUint32(iovs + i * 8 + 4, true);
      const done = each(buf, len);
      total += done;
      if (done < len) break;
    }
    return total;
  }

  functions() {
    const g = (fn) => this.guard(fn);
    return {
      args_sizes_get: g((argc, size) => {
        const v = this.view();
        v.setUint32(argc, this.args.length, true);
        v.setUint32(size, this.args.reduce((n, a) => n + this.encoder.encode(a).length + 1, 0), true);
      }),
      args_get: g((argv, buf) => this.pack(this.args, argv, buf)),
      environ_sizes_get: g((count, size) => {
        const v = this.view();
        v.setUint32(count, this.env.length, true);
        v.setUint32(size, this.env.reduce((n, a) => n + this.encoder.encode(a).length + 1, 0), true);
      }),
      environ_get: g((envp, buf) => this.pack(this.env, envp, buf)),
      clock_time_get: g((id, precision, ptr) => {
        this.view().setBigUint64(ptr, BigInt(Math.round(performance.now() * 1e6)) + (id === 0 ? BigInt(Date.now()) * 1000000n : 0n), true);
      }),
      random_get: g((ptr, len) => {
        crypto.getRandomValues(this.bytes().subarray(ptr, ptr + len));
      }),
      proc_exit: (code) => {
        throw new ExitError(code);
      },
      fd_advise: g((fd) => void this.entry(fd)),
      fd_allocate: g((fd, offset, len) => {
        const { node } = this.entry(fd);
        grow(node, Number(offset + len));
        node.size = Math.max(node.size, Number(offset + len));
      }),
      fd_close: g((fd) => {
        this.entry(fd);
        this.fds.delete(fd);
      }),
      fd_sync: g((fd) => void this.entry(fd)),
      fd_fdstat_get: g((fd, ptr) => {
        const v = this.view();
        let type = FILE;
        let flags = 0;
        if (fd <= 2) type = 2;
        else {
          const e = this.entry(fd);
          type = e.node.type;
          flags = e.append ? FDFLAGS_APPEND : 0;
        }
        v.setUint8(ptr, type);
        v.setUint16(ptr + 2, flags, true);
        v.setBigUint64(ptr + 8, 0xffffffffffffffffn, true);
        v.setBigUint64(ptr + 16, 0xffffffffffffffffn, true);
      }),
      fd_fdstat_set_flags: g((fd, flags) => {
        this.entry(fd).append = (flags & FDFLAGS_APPEND) !== 0;
      }),
      fd_filestat_get: g((fd, ptr) => {
        if (fd <= 2) return this.stat({ type: 2, ino: 0n, mtime: 0n, size: 0 }, ptr);
        this.stat(this.entry(fd).node, ptr);
      }),
      fd_filestat_set_size: g((fd, size) => {
        const { node } = this.entry(fd);
        if (node.type !== FILE) throw new FsError(EISDIR);
        grow(node, Number(size));
        if (Number(size) > node.size) node.data.fill(0, node.size, Number(size));
        node.size = Number(size);
      }),
      fd_prestat_get: g((fd, ptr) => {
        const e = this.entry(fd);
        if (!e.preopen) throw new FsError(EBADF);
        const v = this.view();
        v.setUint8(ptr, 0);
        v.setUint32(ptr + 4, 1, true);
      }),
      fd_prestat_dir_name: g((fd, ptr, len) => {
        if (!this.entry(fd).preopen) throw new FsError(EBADF);
        this.bytes()[ptr] = 0x2f;
      }),
      fd_read: g((fd, iovs, count, out) => {
        let total;
        if (fd === 0) total = 0;
        else {
          const e = this.entry(fd);
          if (e.node.type !== FILE) throw new FsError(EISDIR);
          total = this.gather(iovs, count, (buf, len) => {
            const n = Math.max(0, Math.min(len, e.node.size - e.pos));
            this.bytes().set(e.node.data.subarray(e.pos, e.pos + n), buf);
            e.pos += n;
            return n;
          });
        }
        this.view().setUint32(out, total, true);
      }),
      fd_pread: g((fd, iovs, count, offset, out) => {
        const e = this.entry(fd);
        if (e.node.type !== FILE) throw new FsError(EISDIR);
        let pos = Number(offset);
        const total = this.gather(iovs, count, (buf, len) => {
          const n = Math.max(0, Math.min(len, e.node.size - pos));
          this.bytes().set(e.node.data.subarray(pos, pos + n), buf);
          pos += n;
          return n;
        });
        this.view().setUint32(out, total, true);
      }),
      fd_write: g((fd, iovs, count, out) => {
        let total;
        if (fd === 1 || fd === 2) {
          total = this.gather(iovs, count, (buf, len) => {
            this.sinks[fd](this.bytes().slice(buf, buf + len));
            return len;
          });
        } else {
          const e = this.entry(fd);
          if (e.node.type !== FILE) throw new FsError(EISDIR);
          total = this.gather(iovs, count, (buf, len) => {
            if (e.append) e.pos = e.node.size;
            grow(e.node, e.pos + len);
            e.node.data.set(this.bytes().subarray(buf, buf + len), e.pos);
            e.pos += len;
            e.node.size = Math.max(e.node.size, e.pos);
            return len;
          });
        }
        this.view().setUint32(out, total, true);
      }),
      fd_seek: g((fd, offset, whence, out) => {
        if (fd <= 2) throw new FsError(ESPIPE);
        const e = this.entry(fd);
        if (e.node.type !== FILE) throw new FsError(EISDIR);
        const base = whence === 0 ? 0 : whence === 1 ? e.pos : e.node.size;
        const pos = base + Number(offset);
        if (pos < 0) throw new FsError(EINVAL);
        e.pos = pos;
        this.view().setBigUint64(out, BigInt(pos), true);
      }),
      fd_readdir: g((fd, buf, len, cookie, out) => {
        const e = this.entry(fd);
        if (e.node.type !== DIR) throw new FsError(ENOTDIR);
        const names = ['.', '..', ...e.node.children.keys()];
        const bytes = this.bytes();
        const v = this.view();
        let used = 0;
        for (let i = Number(cookie); i < names.length && used < len; i++) {
          const name = this.encoder.encode(names[i]);
          const child = e.node.children.get(names[i]) ?? e.node;
          const head = new ArrayBuffer(24);
          const h = new DataView(head);
          h.setBigUint64(0, BigInt(i + 1), true);
          h.setBigUint64(8, child.ino, true);
          h.setUint32(16, name.length, true);
          h.setUint8(20, child.type);
          const entry = new Uint8Array(24 + name.length);
          entry.set(new Uint8Array(head));
          entry.set(name, 24);
          const n = Math.min(entry.length, len - used);
          bytes.set(entry.subarray(0, n), buf + used);
          used += n;
          if (n < entry.length) break;
        }
        v.setUint32(out, used, true);
      }),
      path_open: g((fd, dirflags, ptr, len, oflags, rights, inheriting, fdflags, out) => {
        const path = this.string(ptr, len);
        const base = this.entry(fd).node;
        let node;
        try {
          node = this.fs.walk(base, path);
          if (oflags & OFLAGS_EXCL && oflags & OFLAGS_CREAT) throw new FsError(EEXIST);
        } catch (e) {
          if (!(e instanceof FsError) || e.errno !== ENOENT || !(oflags & OFLAGS_CREAT)) throw e;
          const { dir, name } = this.fs.walk(base, path, { parent: true });
          if (!name) throw new FsError(EINVAL);
          node = fileNode();
          dir.children.set(name, node);
        }
        if (oflags & OFLAGS_DIRECTORY && node.type !== DIR) throw new FsError(ENOTDIR);
        if (node.type === FILE && oflags & OFLAGS_TRUNC) node.size = 0;
        const newFd = this.nextFd++;
        this.fds.set(newFd, { node, pos: 0, append: (fdflags & FDFLAGS_APPEND) !== 0 });
        this.view().setUint32(out, newFd, true);
      }),
      path_filestat_get: g((fd, flags, ptr, len, out) => {
        this.stat(this.fs.walk(this.entry(fd).node, this.string(ptr, len)), out);
      }),
      path_create_directory: g((fd, ptr, len) => {
        const { dir, name } = this.fs.walk(this.entry(fd).node, this.string(ptr, len), { parent: true });
        if (!name) throw new FsError(EEXIST);
        if (dir.children.has(name)) throw new FsError(EEXIST);
        dir.children.set(name, dirNode());
      }),
      path_remove_directory: g((fd, ptr, len) => {
        const { dir, name } = this.fs.walk(this.entry(fd).node, this.string(ptr, len), { parent: true });
        const node = name && dir.children.get(name);
        if (!node) throw new FsError(ENOENT);
        if (node.type !== DIR) throw new FsError(ENOTDIR);
        if (node.children.size) throw new FsError(ENOTEMPTY);
        dir.children.delete(name);
      }),
      path_unlink_file: g((fd, ptr, len) => {
        const { dir, name } = this.fs.walk(this.entry(fd).node, this.string(ptr, len), { parent: true });
        const node = name && dir.children.get(name);
        if (!node) throw new FsError(ENOENT);
        if (node.type === DIR) throw new FsError(EISDIR);
        dir.children.delete(name);
      }),
      path_rename: g((fd, ptr, len, newFd, newPtr, newLen) => {
        const from = this.fs.walk(this.entry(fd).node, this.string(ptr, len), { parent: true });
        const to = this.fs.walk(this.entry(newFd).node, this.string(newPtr, newLen), { parent: true });
        const node = from.name && from.dir.children.get(from.name);
        if (!node || !to.name) throw new FsError(ENOENT);
        from.dir.children.delete(from.name);
        to.dir.children.set(to.name, node);
      }),
      path_readlink: g(() => {
        throw new FsError(EINVAL);
      }),
      path_symlink: g(() => {
        throw new FsError(ENOSYS);
      }),
    };
  }

  pack(strings, table, buf) {
    const v = this.view();
    const bytes = this.bytes();
    let at = buf;
    strings.forEach((s, i) => {
      v.setUint32(table + i * 4, at, true);
      const data = this.encoder.encode(s);
      bytes.set(data, at);
      bytes[at + data.length] = 0;
      at += data.length + 1;
    });
  }
}
