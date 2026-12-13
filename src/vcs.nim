import std/[options, tables]
import misc/[custom_async, custom_logger, util, event]
import misc/diff
import workspace
import service, config_provider, vfs, vfs_service

include misc/dynlib_export

{.push gcsafe.}
{.push raises: [].}

logCategory "vcs"

type
  VCSFileStatus* = enum None = ".", Modified = "M", Added = "A", Deleted = "D", Conflict = "U", Untracked = "?", Renamed = "R"
  VCSFileInfo* = object
    stagedStatus*: VCSFileStatus
    unstagedStatus*: VCSFileStatus
    path*: string
    oldPath*: string

  VCSChangelist* = object
    id*: string
    description*: string
    author*: string
    files*: seq[VCSFileInfo]

  VCSCommitInfo* = object
    id*: string
    description*: string
    date*: string
    author*: string

  VCSStashInfo* = object
    id*: string
    description*: string
    date*: string
    author*: string

  VCSCommandResult* = object
    success*: bool
    message*: string

  VersionControlSystem* = ref object of RootObj
    name*: string
    root*: string
    status*: string
    updateStatusImpl*: proc(self: VersionControlSystem) {.gcsafe, raises: [].}
    stageFileImpl*: proc(self: VersionControlSystem, path: string): Future[string] {.gcsafe, async: (raises: []).}
    unstageFileImpl*: proc(self: VersionControlSystem, path: string): Future[string] {.gcsafe, async: (raises: []).}
    revertFileImpl*: proc(self: VersionControlSystem, path: string): Future[string] {.gcsafe, async: (raises: []).}
    getCommittedFileContentImpl*: proc(self: VersionControlSystem, path: string, commit: string = ""): Future[seq[string]] {.gcsafe, async: (raises: []).}
    getStagedFileContentImpl*: proc(self: VersionControlSystem, path: string): Future[seq[string]] {.gcsafe, async: (raises: []).}
    getWorkingFileContentImpl*: proc(self: VersionControlSystem, path: string): Future[seq[string]] {.gcsafe, async: (raises: []).}
    getFileChangesImpl*: proc(self: VersionControlSystem, path: string, staged: bool = false): Future[Option[seq[LineMapping]]] {.gcsafe, async: (raises: []).}
    checkoutFileImpl*: proc(self: VersionControlSystem, path: string): Future[string] {.gcsafe, async: (raises: []).}
    addFileImpl*: proc(self: VersionControlSystem, path: string): Future[string] {.gcsafe, async: (raises: []).}
    getChangedFilesImpl*: proc(self: VersionControlSystem): Future[seq[VCSChangelist]] {.gcsafe, async: (raises: []).}
    getCommitHistoryImpl*: proc(self: VersionControlSystem, maxCount: int = 50): Future[seq[VCSCommitInfo]] {.gcsafe, async: (raises: []).}
    getStashesImpl*: proc(self: VersionControlSystem, maxCount: int = 50, filter: string = ""): Future[seq[VCSStashInfo]] {.gcsafe, async: (raises: []).}
    getBranchesImpl*: proc(self: VersionControlSystem): Future[seq[string]] {.gcsafe, async: (raises: []).}
    getRevisionFilesImpl*: proc(self: VersionControlSystem, revision: string): Future[seq[string]] {.gcsafe, async: (raises: []).}
    checkIgnoredImpl*: proc(self: VersionControlSystem, paths: seq[string], directories: bool): Future[Option[seq[string]]] {.gcsafe, async: (raises: []).}
    stageAllImpl*: proc(self: VersionControlSystem): Future[VCSCommandResult] {.gcsafe, async: (raises: []).}
    unstageAllImpl*: proc(self: VersionControlSystem): Future[VCSCommandResult] {.gcsafe, async: (raises: []).}
    commitImpl*: proc(self: VersionControlSystem, message: string, amend: bool): Future[VCSCommandResult] {.gcsafe, async: (raises: []).}
    checkoutRevisionImpl*: proc(self: VersionControlSystem, revision: string): Future[VCSCommandResult] {.gcsafe, async: (raises: []).}
    resetSoftImpl*: proc(self: VersionControlSystem): Future[VCSCommandResult] {.gcsafe, async: (raises: []).}
    stashImpl*: proc(self: VersionControlSystem): Future[VCSCommandResult] {.gcsafe, async: (raises: []).}
    stashPopImpl*: proc(self: VersionControlSystem): Future[VCSCommandResult] {.gcsafe, async: (raises: []).}
    pushImpl*: proc(self: VersionControlSystem): Future[VCSCommandResult] {.gcsafe, async: (raises: []).}
    pullImpl*: proc(self: VersionControlSystem): Future[VCSCommandResult] {.gcsafe, async: (raises: []).}
    fetchImpl*: proc(self: VersionControlSystem): Future[VCSCommandResult] {.gcsafe, async: (raises: []).}

type
  VCSDetector* = proc(rootDir: string): seq[VersionControlSystem] {.gcsafe, raises: [].}

  VCSService* = ref object of Service
    config*: ConfigService
    workspace*: Workspace
    versionControlSystems*: seq[VersionControlSystem]
    vfs*: VFS
    detectors*: Table[string, VCSDetector]
    onVcsRegistered*: Event[VersionControlSystem]

func serviceName*(_: typedesc[VCSService]): string = "VCSService"

{.push apprtl, gcsafe, raises: [].}
proc vcsGetVcsForFile(self: VCSService, file: string): Option[VersionControlSystem]
{.pop.}

proc getVcsForFile*(self: VCSService, file: string): Option[VersionControlSystem] = vcsGetVcsForFile(self, file)

proc updateStatus*(self: VersionControlSystem) =
  if self.updateStatusImpl != nil:
    self.updateStatusImpl(self)

proc stageFile*(self: VersionControlSystem, path: string): Future[string] {.gcsafe, async: (raises: []).} =
  if self.stageFileImpl != nil:
    return await self.stageFileImpl(self, path)

proc unstageFile*(self: VersionControlSystem, path: string): Future[string] {.gcsafe, async: (raises: []).} =
  if self.unstageFileImpl != nil:
    return await self.unstageFileImpl(self, path)

proc revertFile*(self: VersionControlSystem, path: string): Future[string] {.gcsafe, async: (raises: []).} =
  if self.revertFileImpl != nil:
    return await self.revertFileImpl(self, path)

proc getCommittedFileContent*(self: VersionControlSystem, path: string, commit: string = ""): Future[seq[string]] {.gcsafe, async: (raises: []).} =
  if self.getCommittedFileContentImpl != nil:
    return await self.getCommittedFileContentImpl(self, path, commit)

proc getStagedFileContent*(self: VersionControlSystem, path: string): Future[seq[string]] {.gcsafe, async: (raises: []).} =
  if self.getStagedFileContentImpl != nil:
    return await self.getStagedFileContentImpl(self, path)

proc getWorkingFileContent*(self: VersionControlSystem, path: string): Future[seq[string]] {.gcsafe, async: (raises: []).} =
  if self.getWorkingFileContentImpl != nil:
    return await self.getWorkingFileContentImpl(self, path)

proc getFileChanges*(self: VersionControlSystem, path: string, staged: bool = false): Future[Option[seq[LineMapping]]] {.gcsafe, async: (raises: []).} =
  if self.getFileChangesImpl != nil:
    return await self.getFileChangesImpl(self, path, staged)

proc checkoutFile*(self: VersionControlSystem, path: string): Future[string] {.gcsafe, async: (raises: []).} =
  if self.checkoutFileImpl != nil:
    return await self.checkoutFileImpl(self, path)

proc addFile*(self: VersionControlSystem, path: string): Future[string] {.gcsafe, async: (raises: []).} =
  if self.addFileImpl != nil:
    return await self.addFileImpl(self, path)

proc getChangedFiles*(self: VersionControlSystem): Future[seq[VCSChangelist]] {.gcsafe, async: (raises: []).} =
  if self.getChangedFilesImpl != nil:
    return await self.getChangedFilesImpl(self)

proc getCommitHistory*(self: VersionControlSystem, maxCount: int = 50): Future[seq[VCSCommitInfo]] {.gcsafe, async: (raises: []).} =
  if self.getCommitHistoryImpl != nil:
    return await self.getCommitHistoryImpl(self, maxCount)

proc getStashes*(self: VersionControlSystem, maxCount: int = 50, filter: string = ""): Future[seq[VCSStashInfo]] {.gcsafe, async: (raises: []).} =
  if self.getStashesImpl != nil:
    return await self.getStashesImpl(self, maxCount, filter)

proc getBranches*(self: VersionControlSystem): Future[seq[string]] {.gcsafe, async: (raises: []).} =
  if self.getBranchesImpl != nil:
    return await self.getBranchesImpl(self)

## Lists the paths (relative to the root) changed by a commit, a stash (`stash@{n}`) or the index (`staged`).
proc getRevisionFiles*(self: VersionControlSystem, revision: string): Future[seq[string]] {.gcsafe, async: (raises: []).} =
  if self.getRevisionFilesImpl != nil:
    return await self.getRevisionFilesImpl(self, revision)

## Returns the subset of `paths` (absolute, directories with trailing slash) which are ignored, or none on failure.
proc checkIgnored*(self: VersionControlSystem, paths: seq[string], directories: bool): Future[Option[seq[string]]] {.gcsafe, async: (raises: []).} =
  if self.checkIgnoredImpl != nil:
    return await self.checkIgnoredImpl(self, paths, directories)

const unsupportedMessage = "Operation not supported by this version control system"

template vcsCommand(procName: untyped, implField: untyped) =
  proc procName*(self: VersionControlSystem): Future[VCSCommandResult] {.gcsafe, async: (raises: []).} =
    if self.implField == nil:
      return VCSCommandResult(success: false, message: unsupportedMessage)
    return await self.implField(self)

vcsCommand(stageAll, stageAllImpl)
vcsCommand(unstageAll, unstageAllImpl)
vcsCommand(resetSoft, resetSoftImpl)
vcsCommand(stash, stashImpl)
vcsCommand(stashPop, stashPopImpl)
vcsCommand(push, pushImpl)
vcsCommand(pull, pullImpl)
vcsCommand(fetch, fetchImpl)

## Commits the staged changes. With `amend`, replaces the last commit; an empty message then keeps the old one.
proc commit*(self: VersionControlSystem, message: string, amend: bool = false): Future[VCSCommandResult] {.gcsafe, async: (raises: []).} =
  if self.commitImpl == nil:
    return VCSCommandResult(success: false, message: unsupportedMessage)
  return await self.commitImpl(self, message, amend)

proc checkoutRevision*(self: VersionControlSystem, revision: string): Future[VCSCommandResult] {.gcsafe, async: (raises: []).} =
  if self.checkoutRevisionImpl == nil:
    return VCSCommandResult(success: false, message: unsupportedMessage)
  return await self.checkoutRevisionImpl(self, revision)

func isUntracked*(fileInfo: VCSFileInfo): bool = fileInfo.unstagedStatus == Untracked

when implModule:
  import std/[strutils, sugar]
  import misc/[event]

  addBuiltinService(VCSService, Workspace, ConfigService, VFSService)

  proc handleWorkspaceFolderAdded(self: VCSService, path: string) {.async: (raises: []).} =
    try:
      for detector in self.detectors.values:
        for vcs in detector(path):
          self.versionControlSystems.add vcs
          self.onVcsRegistered.invoke(vcs)

    except CatchableError as e:
      log lvlError, &"Failed to detect version control systems: {e.msg}\n{e.getStackTrace()}"

  method init*(self: VCSService): Future[Result[void, ref CatchableError]] {.async: (raises: []).} =
    log lvlInfo, &"VCSService.init"
    self.config = self.services.getServiceChecked(ConfigService)
    self.vfs = self.services.getServiceChecked(VFSService).vfs
    self.workspace = self.services.getServiceChecked(Workspace)
    discard self.workspace.onWorkspaceFolderAdded.subscribe (path: string) => asyncSpawn(self.handleWorkspaceFolderAdded(path))

    return ok()

  proc vcsGetVcsForFile(self: VCSService, file: string): Option[VersionControlSystem] =
    result = VersionControlSystem.none
    let absolutePath = self.workspace.getAbsolutePath(file)
    var longestMatch = -1
    for vcs in self.versionControlSystems:
      if file == "@":
        return vcs.some
      if absolutePath.startsWith(vcs.root):
        if vcs.root.len > longestMatch:
          result = vcs.some
          longestMatch = vcs.root.len
