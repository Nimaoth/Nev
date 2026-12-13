if (!ENVIRONMENT_IS_PTHREAD) {
  const home = "/home/web_user";
  const marker = home + "/.nev-browser-initialized";
  const seed = "/nev-browser-seed";
  const dependency = "nev-home-restore";
  let initializing = true;

  function fail(error) {
    abort("Could not initialize browser file storage: " + error);
  }

  function copySeed(source, destination) {
    for (const name of FS.readdir(source)) {
      if (name === "." || name === "..") continue;
      const sourcePath = source + "/" + name;
      const destinationPath = destination + "/" + name;
      if (FS.isDir(FS.stat(sourcePath).mode)) {
        if (!FS.analyzePath(destinationPath).exists) FS.mkdir(destinationPath);
        copySeed(sourcePath, destinationPath);
      } else if (!FS.analyzePath(destinationPath).exists) {
        FS.writeFile(destinationPath, FS.readFile(sourcePath));
      }
    }
  }

  Module.noInitialRun = true;
  Module.preRun = Module.preRun || [];
  Module.preRun.push(function () {
    const queuePersist = IDBFS.queuePersist;
    const syncfs = IDBFS.syncfs;
    IDBFS.queuePersist = function (mount) {
      if (!initializing) queuePersist(mount);
    };
    IDBFS.syncfs = function (mount, populate, callback) {
      syncfs(mount, populate, function (error) {
        if (error && !initializing) Module.onPersistenceError(error);
        callback(error);
      });
    };

    addRunDependency(dependency);
    try {
      FS.mount(IDBFS, { autoPersist: true }, home);
      // IDBFS autoPersist does not queue empty file creation or truncation.
      const root = FS.lookupPath(home).node;
      const nodeOps = root.node_ops;
      const mknod = nodeOps.mknod;
      const setattr = nodeOps.setattr;
      nodeOps.mknod = function (parent, name, mode, dev) {
        const node = mknod(parent, name, mode, dev);
        IDBFS.queuePersist(root.mount);
        return node;
      };
      nodeOps.setattr = function (node, attr) {
        setattr(node, attr);
        if (attr.size !== undefined) {
          // IDBFS compares mtimes; MEMFS truncation does not update this one.
          node.mtime = Math.max(Date.now(), Number(node.mtime) + 1);
        }
        if (attr.size !== undefined || attr.mode !== undefined || attr.mtime !== undefined) {
          IDBFS.queuePersist(root.mount);
        }
      };
      FS.syncfs(true, function (error) {
        if (error) {
          fail(error);
          return;
        }
        removeRunDependency(dependency);
      });
    } catch (error) {
      fail(error);
    }
  });

  Module.onRuntimeInitialized = function () {
    try {
      if (FS.analyzePath(marker).exists) {
        initializing = false;
        callMain();
        return;
      }
      copySeed(seed, home);
      FS.writeFile(marker, "1\n");
      FS.syncfs(false, function (error) {
        if (error) {
          fail(error);
          return;
        }
        initializing = false;
        callMain();
      });
    } catch (error) {
      fail(error);
    }
  };
}
