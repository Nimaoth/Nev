#use workspace lisp vfs_service
import std/[strutils, strformat, options]
import misc/[custom_async, util, custom_logger]
import vfs
import vcs

const currentSourcePath2 = currentSourcePath()
include module_base

{.push gcsafe.}
{.push raises: [].}

# Local Git backend based on libgit2, used where the git executable can't be run (the browser).
when implModule and defined(emscripten):
  import std/[os, tables]
  import misc/[delayed_task, diff]
  import service, config_provider

  {.compile: "nev_libgit2.c".}

  logCategory "vcs-libgit2"

  type
    StatusCallback = proc(ctx: pointer, path, oldPath: cstring, staged, unstaged: char) {.cdecl, gcsafe, raises: [].}
    LogCallback = proc(ctx: pointer, id, summary, date, author: cstring) {.cdecl, gcsafe, raises: [].}
    HunkCallback = proc(ctx: pointer, oldStart, oldLines, newStart, newLines: cint) {.cdecl, gcsafe, raises: [].}
    LineCallback = proc(ctx: pointer, content: cstring, length: csize_t) {.cdecl, gcsafe, raises: [].}

  proc nevGitOpen(path: cstring): pointer {.importc: "nev_git_open", cdecl.}
  proc nevGitBranch(repo: pointer, name: cstring, nameSize: csize_t, ahead, behind: ptr cint): cint {.importc: "nev_git_branch", cdecl.}
  proc nevGitStatus(repo: pointer, callback: StatusCallback, ctx: pointer): cint {.importc: "nev_git_status", cdecl.}
  proc nevGitLog(repo: pointer, maxCount: cint, callback: LogCallback, ctx: pointer): cint {.importc: "nev_git_log", cdecl.}
  proc nevGitRead(repo: pointer, spec: cstring, data: ptr cstring, length: ptr csize_t): cint {.importc: "nev_git_read", cdecl.}
  proc nevGitFree(data: pointer) {.importc: "nev_git_free", cdecl.}
  proc nevGitDiff(repo: pointer, path: cstring, staged: cint, hunk: HunkCallback, line: LineCallback, ctx: pointer): cint {.importc: "nev_git_diff", cdecl.}
  proc nevGitStage(repo: pointer, path: cstring, exists: cint): cint {.importc: "nev_git_stage", cdecl.}
  proc nevGitUnstage(repo: pointer, path: cstring): cint {.importc: "nev_git_unstage", cdecl.}
  proc nevGitRevert(repo: pointer, path: cstring): cint {.importc: "nev_git_revert", cdecl.}
  proc nevGitLastError(): cstring {.importc: "nev_git_last_error", cdecl.}

  type
    VersionControlSystemLibgit2* = ref object of VersionControlSystem
      repo: pointer
      settings: ConfigStore
      updateStatusTask: DelayedTask

    StatusContext = object
      staged: seq[VCSFileInfo]
      working: seq[VCSFileInfo]
      root: string

    LogContext = object
      commits: seq[VCSCommitInfo]

    DiffContext = object
      mappings: seq[LineMapping]

  proc lastError(): string = $nevGitLastError()

  proc parseStatus(status: char): VCSFileStatus =
    case status
    of 'M': Modified
    of 'A': Added
    of 'D': Deleted
    of 'U': Conflict
    of '?': Untracked
    of 'R': Renamed
    else: None

  proc relativePath(self: VersionControlSystemLibgit2, path: string): string =
    let root = self.root.replace('\\', '/').strip(leading = false, chars = {'/'})
    result = path.replace('\\', '/')
    if root.len > 0 and result.startsWith(root & "/"):
      result = result[root.len + 1..^1]
    result = result.strip(chars = {'/'})

  proc splitContent(content: string): seq[string] =
    result = content.split('\n')
    if result.len > 0 and result[^1] == "":
      result.setLen(result.len - 1)

  proc readRevision(self: VersionControlSystemLibgit2, spec: string): seq[string] =
    var data: cstring
    var length: csize_t
    if nevGitRead(self.repo, spec.cstring, addr data, addr length) != 0:
      log lvlWarn, &"Failed to read '{spec}': {lastError()}"
      return @[]
    defer: nevGitFree(data)
    var content = newString(length.int)
    if length > 0:
      copyMem(addr content[0], data, length.int)
    return splitContent(content)

  proc statusCallback(ctx: pointer, path, oldPath: cstring, staged, unstaged: char) {.cdecl, gcsafe, raises: [].} =
    let context = cast[ptr StatusContext](ctx)
    let info = VCSFileInfo(
      stagedStatus: parseStatus(staged),
      unstagedStatus: parseStatus(unstaged),
      path: context.root // $path,
      oldPath: if oldPath.len > 0: context.root // $oldPath else: "",
    )
    if info.stagedStatus != None:
      context.staged.add info
    else:
      context.working.add info

  proc logCallback(ctx: pointer, id, summary, date, author: cstring) {.cdecl, gcsafe, raises: [].} =
    cast[ptr LogContext](ctx).commits.add VCSCommitInfo(
      id: $id, description: $summary, date: $date, author: $author)

  proc hunkCallback(ctx: pointer, oldStart, oldLines, newStart, newLines: cint) {.cdecl, gcsafe, raises: [].} =
    # Zero-length ranges refer to the line after which the change happens.
    proc range(start, count: cint): (int, int) =
      if count == 0: (start.int, start.int) else: (start.int - 1, start.int - 1 + count.int)
    cast[ptr DiffContext](ctx).mappings.add LineMapping(source: range(oldStart, oldLines), target: range(newStart, newLines))

  proc lineCallback(ctx: pointer, content: cstring, length: csize_t) {.cdecl, gcsafe, raises: [].} =
    let context = cast[ptr DiffContext](ctx)
    if context.mappings.len == 0:
      return
    var line = newString(length.int)
    if length > 0:
      copyMem(addr line[0], content, length.int)
    line.removeSuffix('\n')
    context.mappings[^1].lines.add line

  proc libgit2UpdateStatus(self: VersionControlSystemLibgit2) =
    var name = newString(256)
    var ahead, behind: cint
    if nevGitBranch(self.repo, name.cstring, name.len.csize_t, addr ahead, addr behind) != 0:
      log lvlWarn, &"Failed to update git status: {lastError()}"
      return
    name.setLen(name.cstring.len)
    self.status = &"{name} {max(ahead, 0)}↑ {max(behind, 0)}↓"

  proc libgit2GetChangedFiles(self: VersionControlSystemLibgit2): Future[seq[VCSChangelist]] {.gcsafe, async: (raises: []).} =
    var context = StatusContext(root: self.root)
    if nevGitStatus(self.repo, statusCallback, addr context) != 0:
      log lvlWarn, &"Failed to get git status: {lastError()}"
      return @[]

    if context.staged.len > 0:
      result.add VCSChangelist(id: "staged", description: "Staged changes", files: context.staged)
    if context.working.len > 0:
      result.add VCSChangelist(id: "working", description: "Working changes", files: context.working)

  proc libgit2GetCommitHistory(self: VersionControlSystemLibgit2, maxCount: int): Future[seq[VCSCommitInfo]] {.gcsafe, async: (raises: []).} =
    var context = LogContext()
    if nevGitLog(self.repo, maxCount.cint, logCallback, addr context) != 0:
      log lvlWarn, &"Failed to get git history: {lastError()}"
    return context.commits

  proc libgit2Stage(self: VersionControlSystemLibgit2, path: string): Future[string] {.gcsafe, async: (raises: []).} =
    let path = self.relativePath(path)
    let exists = fileExists(self.root // path)
    if nevGitStage(self.repo, path.cstring, exists.cint) != 0:
      return lastError()

  proc libgit2Unstage(self: VersionControlSystemLibgit2, path: string): Future[string] {.gcsafe, async: (raises: []).} =
    if nevGitUnstage(self.repo, self.relativePath(path).cstring) != 0:
      return lastError()

  proc libgit2Revert(self: VersionControlSystemLibgit2, path: string): Future[string] {.gcsafe, async: (raises: []).} =
    if nevGitRevert(self.repo, self.relativePath(path).cstring) != 0:
      return lastError()

  proc libgit2GetCommittedFileContent(self: VersionControlSystemLibgit2, path: string, commit: string): Future[seq[string]] {.gcsafe, async: (raises: []).} =
    let commit = if commit == "": "HEAD" else: commit
    return self.readRevision(commit & ":" & self.relativePath(path))

  proc libgit2GetStagedFileContent(self: VersionControlSystemLibgit2, path: string): Future[seq[string]] {.gcsafe, async: (raises: []).} =
    return self.readRevision(":" & self.relativePath(path))

  proc libgit2GetWorkingFileContent(self: VersionControlSystemLibgit2, path: string): Future[seq[string]] {.gcsafe, async: (raises: []).} =
    try:
      return splitContent(readFile(self.root // self.relativePath(path)))
    except CatchableError:
      return @[]

  proc libgit2GetFileChanges(self: VersionControlSystemLibgit2, path: string, staged: bool): Future[Option[seq[LineMapping]]] {.gcsafe, async: (raises: []).} =
    var context = DiffContext()
    let res = nevGitDiff(self.repo, self.relativePath(path).cstring, staged.cint, hunkCallback, lineCallback, addr context)
    if res != 0:
      if res < 0:
        log lvlWarn, &"Failed to diff '{path}': {lastError()}"
      return seq[LineMapping].none
    return context.mappings.some

  proc newVersionControlSystemLibgit2*(root: string, repo: pointer, settings: ConfigStore): VersionControlSystemLibgit2 =
    new result
    result.name = "Git"
    result.root = root
    result.repo = repo
    result.settings = settings
    result.updateStatusImpl = proc(self: VersionControlSystem) {.gcsafe, raises: [].} =
      self.VersionControlSystemLibgit2.libgit2UpdateStatus()
    result.getChangedFilesImpl = proc(self: VersionControlSystem): Future[seq[VCSChangelist]] {.gcsafe, async: (raises: []).} =
      return await self.VersionControlSystemLibgit2.libgit2GetChangedFiles()
    result.getCommitHistoryImpl = proc(self: VersionControlSystem, maxCount: int = 50): Future[seq[VCSCommitInfo]] {.gcsafe, async: (raises: []).} =
      return await self.VersionControlSystemLibgit2.libgit2GetCommitHistory(maxCount)
    result.stageFileImpl = proc(self: VersionControlSystem, path: string): Future[string] {.gcsafe, async: (raises: []).} =
      return await self.VersionControlSystemLibgit2.libgit2Stage(path)
    result.unstageFileImpl = proc(self: VersionControlSystem, path: string): Future[string] {.gcsafe, async: (raises: []).} =
      return await self.VersionControlSystemLibgit2.libgit2Unstage(path)
    result.revertFileImpl = proc(self: VersionControlSystem, path: string): Future[string] {.gcsafe, async: (raises: []).} =
      return await self.VersionControlSystemLibgit2.libgit2Revert(path)
    result.getCommittedFileContentImpl = proc(self: VersionControlSystem, path: string, commit: string = ""): Future[seq[string]] {.gcsafe, async: (raises: []).} =
      return await self.VersionControlSystemLibgit2.libgit2GetCommittedFileContent(path, commit)
    result.getStagedFileContentImpl = proc(self: VersionControlSystem, path: string): Future[seq[string]] {.gcsafe, async: (raises: []).} =
      return await self.VersionControlSystemLibgit2.libgit2GetStagedFileContent(path)
    result.getWorkingFileContentImpl = proc(self: VersionControlSystem, path: string): Future[seq[string]] {.gcsafe, async: (raises: []).} =
      return await self.VersionControlSystemLibgit2.libgit2GetWorkingFileContent(path)
    result.getFileChangesImpl = proc(self: VersionControlSystem, path: string, staged: bool = false): Future[Option[seq[LineMapping]]] {.gcsafe, async: (raises: []).} =
      return await self.VersionControlSystemLibgit2.libgit2GetFileChanges(path, staged)

    let self = result
    self.libgit2UpdateStatus()
    self.updateStatusTask = startDelayed(self.settings.get("git.update-status-interval", 5000), true):
      self.updateStatusTask.interval = self.settings.get("git.update-status-interval", 5000).int64
      self.libgit2UpdateStatus()

  proc detectLibgit2(path: string): seq[VersionControlSystem] =
    if not dirExists(path // ".git"):
      return
    let repo = nevGitOpen(path.cstring)
    if repo == nil:
      log lvlWarn, &"Failed to open git repository in {path}: {lastError()}"
      return
    log lvlInfo, &"Found git repository in {path}"
    let config = getServiceChecked(ConfigService).runtime
    return @[newVersionControlSystemLibgit2(path, repo, config).VersionControlSystem]

  proc init_module_vcs_libgit2*() {.cdecl, exportc, dynlib.} =
    let services = getServices()
    if services == nil:
      log lvlWarn, &"Failed to initialize init_module_vcs_libgit2: no services found"
      return

    services.getServiceChecked(VCSService).detectors["git"] = detectLibgit2
