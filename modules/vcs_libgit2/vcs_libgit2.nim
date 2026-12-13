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
    NameCallback = proc(ctx: pointer, name: cstring) {.cdecl, gcsafe, raises: [].}
    StashCallback = proc(ctx: pointer, index: cint, message: cstring) {.cdecl, gcsafe, raises: [].}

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
  proc nevGitBranches(repo: pointer, callback: NameCallback, ctx: pointer): cint {.importc: "nev_git_branches", cdecl.}
  proc nevGitRevisionFiles(repo: pointer, revision: cstring, callback: NameCallback, ctx: pointer): cint {.importc: "nev_git_revision_files", cdecl.}
  proc nevGitIsIgnored(repo: pointer, path: cstring, useIndex: cint): cint {.importc: "nev_git_is_ignored", cdecl.}
  proc nevGitStageAll(repo: pointer): cint {.importc: "nev_git_stage_all", cdecl.}
  proc nevGitUnstageAll(repo: pointer): cint {.importc: "nev_git_unstage_all", cdecl.}
  proc nevGitCommit(repo: pointer, message: cstring, amend: cint): cint {.importc: "nev_git_commit", cdecl.}
  proc nevGitCheckout(repo: pointer, revision: cstring): cint {.importc: "nev_git_checkout", cdecl.}
  proc nevGitResetSoft(repo: pointer): cint {.importc: "nev_git_reset_soft", cdecl.}
  proc nevGitStash(repo: pointer): cint {.importc: "nev_git_stash", cdecl.}
  proc nevGitStashPop(repo: pointer): cint {.importc: "nev_git_stash_pop", cdecl.}
  proc nevGitStashes(repo: pointer, callback: StashCallback, ctx: pointer): cint {.importc: "nev_git_stashes", cdecl.}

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

  proc nameCallback(ctx: pointer, name: cstring) {.cdecl, gcsafe, raises: [].} =
    cast[ptr seq[string]](ctx)[].add $name

  proc stashCallback(ctx: pointer, index: cint, message: cstring) {.cdecl, gcsafe, raises: [].} =
    cast[ptr seq[VCSStashInfo]](ctx)[].add VCSStashInfo(id: "stash@{" & $index & "}", description: $message)

  proc commandResult(res: cint, message = ""): VCSCommandResult =
    if res == 0:
      VCSCommandResult(success: true, message: message)
    else:
      VCSCommandResult(success: false, message: lastError())

  proc libgit2GetBranches(self: VersionControlSystemLibgit2): Future[seq[string]] {.gcsafe, async: (raises: []).} =
    var branches: seq[string]
    if nevGitBranches(self.repo, nameCallback, addr branches) == 0:
      return branches

  proc libgit2GetRevisionFiles(self: VersionControlSystemLibgit2, revision: string): Future[seq[string]] {.gcsafe, async: (raises: []).} =
    if revision == "staged":
      var context = StatusContext(root: "")
      if nevGitStatus(self.repo, statusCallback, addr context) == 0:
        for info in context.staged:
          result.add info.path
      return
    var files: seq[string]
    if nevGitRevisionFiles(self.repo, revision.cstring, nameCallback, addr files) == 0:
      return files

  proc libgit2CheckIgnored(self: VersionControlSystemLibgit2, paths: seq[string], directories: bool): Future[Option[seq[string]]] {.gcsafe, async: (raises: []).} =
    var ignored = newSeq[string]()
    for path in paths:
      let relative = self.relativePath(path)
      let checked = if path.endsWith("/"): relative & "/" else: relative
      if nevGitIsIgnored(self.repo, checked.cstring, (not directories).cint) != 0:
        ignored.add path
    return ignored.some

  proc libgit2GetStashes(self: VersionControlSystemLibgit2, maxCount: int): Future[seq[VCSStashInfo]] {.gcsafe, async: (raises: []).} =
    var stashes: seq[VCSStashInfo]
    if nevGitStashes(self.repo, stashCallback, addr stashes) == 0:
      stashes.setLen(min(stashes.len, maxCount))
      return stashes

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
    result.getStashesImpl = proc(self: VersionControlSystem, maxCount: int = 50, filter: string = ""): Future[seq[VCSStashInfo]] {.gcsafe, async: (raises: []).} =
      return await self.VersionControlSystemLibgit2.libgit2GetStashes(maxCount)
    result.getBranchesImpl = proc(self: VersionControlSystem): Future[seq[string]] {.gcsafe, async: (raises: []).} =
      return await self.VersionControlSystemLibgit2.libgit2GetBranches()
    result.getRevisionFilesImpl = proc(self: VersionControlSystem, revision: string): Future[seq[string]] {.gcsafe, async: (raises: []).} =
      return await self.VersionControlSystemLibgit2.libgit2GetRevisionFiles(revision)
    result.checkIgnoredImpl = proc(self: VersionControlSystem, paths: seq[string], directories: bool): Future[Option[seq[string]]] {.gcsafe, async: (raises: []).} =
      return await self.VersionControlSystemLibgit2.libgit2CheckIgnored(paths, directories)
    result.stageAllImpl = proc(self: VersionControlSystem): Future[VCSCommandResult] {.gcsafe, async: (raises: []).} =
      return commandResult(nevGitStageAll(self.VersionControlSystemLibgit2.repo))
    result.unstageAllImpl = proc(self: VersionControlSystem): Future[VCSCommandResult] {.gcsafe, async: (raises: []).} =
      return commandResult(nevGitUnstageAll(self.VersionControlSystemLibgit2.repo))
    result.commitImpl = proc(self: VersionControlSystem, message: string, amend: bool): Future[VCSCommandResult] {.gcsafe, async: (raises: []).} =
      return commandResult(nevGitCommit(self.VersionControlSystemLibgit2.repo, message.cstring, amend.cint))
    result.checkoutRevisionImpl = proc(self: VersionControlSystem, revision: string): Future[VCSCommandResult] {.gcsafe, async: (raises: []).} =
      return commandResult(nevGitCheckout(self.VersionControlSystemLibgit2.repo, revision.cstring))
    result.resetSoftImpl = proc(self: VersionControlSystem): Future[VCSCommandResult] {.gcsafe, async: (raises: []).} =
      return commandResult(nevGitResetSoft(self.VersionControlSystemLibgit2.repo))
    result.stashImpl = proc(self: VersionControlSystem): Future[VCSCommandResult] {.gcsafe, async: (raises: []).} =
      return commandResult(nevGitStash(self.VersionControlSystemLibgit2.repo))
    result.stashPopImpl = proc(self: VersionControlSystem): Future[VCSCommandResult] {.gcsafe, async: (raises: []).} =
      return commandResult(nevGitStashPop(self.VersionControlSystemLibgit2.repo))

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
