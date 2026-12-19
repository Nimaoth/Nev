#use command_component layout text_editor_component command_service event_service input_handler toast treesitter session selector_popup finder file_previewer
import std/[options, algorithm, strutils, tables, json, sugar]
import service
import component
import vcs

export component

const currentSourcePath2 = currentSourcePath()
include module_base

# Implementation
when implModule:
  import std/[sets, math, sequtils, os, uri]
  import misc/[custom_logger, util, id, myjsonutils, jsonex, rope_utils, custom_async, delayed_task]
  import text_component, event_service, document_editor, document, view, layout/layout, command_component, platform, view_panel, config_provider
  import nimsumtree/[buffer, clock, rope]
  import command_service, workspace, config_component, text_editor_component, session
  import vfs
  import vmath, chroma
  import theme
  import misc/[render_command]
  import input_handler/input_handler
  import toast
  import selector_popup/builder, finder, file_previewer
  import nuigi
  import custom_widgets
  import file_icons
  import nuigi/widgets
  import nuigi/widgets/tree_table
  import tree_table_session
  import nuigi/layout/flex
  import nuigi/debug/profiler

  logCategory "git-ui"

  const
    GitActionIconSize = 12.0'f32
    GitActionButtonWidth = 18.0'f32
    GitRevertIcon = smallIconSvg("M9 14 L4 9 L9 4 M4 9 H15 A5 5 0 0 1 15 19 H8")
    GitStageIcon = smallIconSvg("M12 5 V19 M5 12 H19")
    GitUnstageIcon = smallIconSvg("M5 12 H19")
    GitRefreshIcon = smallIconSvg("M3 12 A9 9 0 0 1 12 3 A9.75 9.75 0 0 1 18.74 5.74 L21 8 M21 3 V8 H16 M21 12 A9 9 0 0 1 12 21 A9.75 9.75 0 0 1 5.26 18.26 L3 16 M8 16 H3 V21")
    GitMoreIcon = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\">" &
      "<rect x=\"2.5\" y=\"9.5\" width=\"5\" height=\"5\" rx=\"2.5\" fill=\"white\"/>" &
      "<rect x=\"9.5\" y=\"9.5\" width=\"5\" height=\"5\" rx=\"2.5\" fill=\"white\"/>" &
      "<rect x=\"16.5\" y=\"9.5\" width=\"5\" height=\"5\" rx=\"2.5\" fill=\"white\"/></svg>"
    GitBranchIcon = smallIconSvg("M6 3 V15 M6 21 A3 3 0 1 0 6 15 A3 3 0 1 0 6 21 M18 9 A3 3 0 1 0 18 3 A3 3 0 1 0 18 9 M18 9 C18 14 6 12 6 15")
    GitMessageEditorHeight = 90.0'f32

  type
    GitNodeKind = enum
      gkRoot, gkRepo, gkChangelist, gkFile, gkCommitsGroup, gkCommit, gkBranchesGroup, gkBranch

    RepoState = ref object
      vcs: VersionControlSystem
      changelists: seq[VCSChangelist]
      commits: seq[VCSCommitInfo]
      branches: seq[string]

    # Immutable snapshot of the tree shown by the tree table; rebuilt whenever repository data changes.
    GitNode = ref object
      kind: GitNodeKind
      parent: GitNode
      children: seq[GitNode]
      key: string
      label: string
      id: string
      repo: RepoState
      file: VCSFileInfo
      index: int
      path: seq[int]

    GitTreeCursor = ref object of TreeCursor
      node: GitNode

    GitUiView* = ref object of View
      eventHandlers*: Table[string, EventHandler]
      events*: EventHandlerService
      editors*: DocumentEditorService
      platform*: Platform
      vcsService*: VCSService
      themes: ThemeService
      lastMessage*: string = "Refreshed"
      lastMessageError*: bool = false
      commitDoc: Document
      commitEditor*: DocumentEditor
      editCommit*: bool
      savedCommitMessage*: string
      commitOnMessageSave*: bool = false

      repos: seq[RepoState]
      treeRoot: GitNode
      treeState: TreeTable
      nodesByKey: Table[string, GitNode]
      selectableNodes: seq[GitNode]
      selectedKey: string
      autoExpanded: HashSet[string]
      expandRequested: bool
      messages: Table[string, string]
      editRepo: RepoState
      focusMessageRepo: RepoState
      messageInputNodes: seq[UiNodeId]
      messageInputHandler: EventHandler
      contextRepo: RepoState
      menuRepo: RepoState
      menuX: float32
      menuY: float32

      lastUpdate: int = 0
      actionsMenuOpen: bool = false
      repositoryWatches: Table[string, VFSWatchHandle]
      refreshTask: DelayedTask
      refreshPending: bool = false
      refreshing: bool = false

  var gitUiViewInstance: GitUiView

  proc gitUiDiffSelected(view: GitUiView) {.raises: [], gcsafe.}
  proc gitUiPush(view: GitUiView) {.gcsafe, raises: [].}
  proc gitUiPull(view: GitUiView) {.gcsafe, raises: [].}
  proc gitUiSyncRepo(view: GitUiView) {.gcsafe, raises: [].}
  proc gitUiShowRevisionFiles(view: GitUiView, node: GitNode) {.gcsafe, raises: [].}
  proc gitUiFetch(view: GitUiView) {.gcsafe, raises: [].}
  proc gitUiStash(view: GitUiView) {.gcsafe, raises: [].}
  proc gitUiStashPop(view: GitUiView) {.gcsafe, raises: [].}
  proc gitUiResetSoft(view: GitUiView) {.gcsafe, raises: [].}
  proc gitUiCommit(view: GitUiView) {.gcsafe, raises: [].}
  proc gitUiCommitAmend(view: GitUiView) {.gcsafe, raises: [].}
  proc gitUiCommitEditStart(view: GitUiView) {.gcsafe, raises: [].}
  proc gitUiCommitEditCancel(view: GitUiView) {.gcsafe, raises: [].}
  proc gitUiCommitEditConfirm(view: GitUiView) {.gcsafe, raises: [].}
  proc gitUiStageAll(view: GitUiView) {.gcsafe, raises: [].}
  proc gitUiStageSelected(view: GitUiView) {.gcsafe, raises: [].}
  proc gitUiUnstageSelected(view: GitUiView) {.gcsafe, raises: [].}
  proc gitUiRevertSelected(view: GitUiView) {.gcsafe, raises: [].}
  proc gitUiSwitchBranch(view: GitUiView) {.gcsafe, raises: [].}
  proc gitUiRefresh(view: GitUiView) {.gcsafe, raises: [].}

  proc saveGitUiSession(view: GitUiView): JsonNode {.gcsafe, raises: [].} =
    result = newJObject()
    let messages = newJObject()
    for root, message in view.messages:
      messages[root] = %message
    if view.editCommit and view.editRepo != nil:
      messages[view.editRepo.vcs.root] = %($view.commitDoc.getTextComponent().get.content)
    result["commitMessages"] = messages
    result["treeExpansion"] = view.treeState.saveTreeExpansion()
    result["autoExpanded"] = view.autoExpanded.saveTreeDefaults()

  proc loadGitUiSession(view: GitUiView, data: JsonNode) {.gcsafe, raises: [].} =
    try:
      if data == nil or data.kind != JObject:
        raise newException(ValueError, "Git UI session data must be an object")
      var messages: Table[string, string]
      if data.hasKey("commitMessages"):
        let states = data["commitMessages"]
        if states.kind != JObject:
          raise newException(ValueError, "commitMessages must be an object")
        for key, state in states:
          if state.kind != JString:
            raise newException(ValueError, "Commit message must be a string")
          messages[key] = state.getStr()
      let expansion = if data.hasKey("treeExpansion"):
        loadTreeExpansion(data["treeExpansion"]) else: @[]
      let defaults = if data.hasKey("autoExpanded"):
        loadTreeDefaults(data["autoExpanded"]) else: initHashSet[string]()
      view.messages = messages
      view.autoExpanded = defaults
      view.treeState.restoreExpansionState(expansion)
      view.markDirty()
    except CatchableError as e:
      log lvlError, "Failed to restore Git UI session state: ", e.msg

  proc commitMessage(view: GitUiView): string =
    $view.commitDoc.getTextComponent().get.content

  proc getGitUiView(): GitUiView =
    {.gcsafe.}:
      if gitUiViewInstance.isNil:
        raise newException(ValueError, "Git UI not initialized")
      gitUiViewInstance

  proc `commitMessage=`(view: GitUiView, message: string) =
    let text = view.commitDoc.getTextComponent().get
    let range = point(0, 0)...text.content.endPoint
    text.withTransaction:
      discard text.edit([range], [range], [message])
    view.commitEditor.getTextEditorComponent().get.selection = text.content.endPoint.toRange

  proc requestRender(self: GitUiView) =
    self.markDirty()
    let platformService = getServiceChecked(PlatformService)
    platformService.platform.requestedRender = true

  proc setMessage(self: GitUiView, msg: string) =
    self.lastMessage = msg
    self.lastMessageError = false
    getServiceChecked(ToastService).showToast("Git", msg, "info")
    self.requestRender()

  proc setError(self: GitUiView, msg: string) =
    self.lastMessage = msg
    self.lastMessageError = true
    getServiceChecked(ToastService).showToast("Git", msg, "error")
    self.requestRender()

  proc repoName(repo: RepoState): string =
    let root = repo.vcs.root.strip(leading = false, chars = {'/', '\\'})
    result = root.extractFilename
    if result.len == 0:
      result = repo.vcs.root

  # Status strings look like "main 0↑ 1↓" (see vcs_git).
  proc parseRepoStatus(status: string): tuple[branch: string, ahead: int, behind: int, hasCounts: bool] =
    let parts = status.splitWhitespace()
    if parts.len >= 3 and parts[^2].endsWith("↑") and parts[^1].endsWith("↓"):
      var ahead = parts[^2]
      var behind = parts[^1]
      ahead.removeSuffix("↑")
      behind.removeSuffix("↓")
      try:
        result = (parts[0 .. ^3].join(" "), ahead.parseInt, behind.parseInt, true)
        return
      except ValueError:
        discard
    result = (status, 0, 0, false)

  proc relativeDirectory(repoRoot, path: string): string =
    var relative = path.replace('\\', '/')
    let root = repoRoot.replace('\\', '/').strip(leading = false, chars = {'/'})
    if root.len > 0 and relative.toLowerAscii.startsWith(root.toLowerAscii & "/"):
      relative = relative[root.len + 1 .. ^1]
    relative = relative.strip(leading = false, chars = {'/'})
    result = relative.splitPath.head

  proc add(parent, node: GitNode) =
    node.parent = parent
    node.index = parent.children.len
    node.path = parent.path & node.index
    parent.children.add node

  proc registerNode(view: GitUiView, node: GitNode) =
    view.nodesByKey[node.key] = node
    if node.kind in {gkFile, gkCommit, gkBranch}:
      view.selectableNodes.add node
    for child in node.children:
      view.registerNode(child)

  proc rebuildTree(view: GitUiView) =
    let root = GitNode(kind: gkRoot, key: "git")
    for repo in view.repos:
      let repoKey = "repo:" & repo.vcs.root
      let repoNode = GitNode(kind: gkRepo, key: repoKey, label: repo.repoName, repo: repo)
      root.add repoNode
      for changelist in repo.changelists:
        let changelistKey = repoKey & "/changelist:" & changelist.id
        let changelistNode = GitNode(kind: gkChangelist, key: changelistKey,
          label: changelist.description, id: changelist.id, repo: repo)
        repoNode.add changelistNode
        for file in changelist.files:
          changelistNode.add GitNode(kind: gkFile, key: changelistKey & "/file:" & file.path,
            label: file.path, repo: repo, file: file)
      if repo.commits.len > 0:
        let group = GitNode(kind: gkCommitsGroup, key: repoKey & "/commits",
          label: "Recent Commits", repo: repo)
        repoNode.add group
        for commit in repo.commits:
          group.add GitNode(kind: gkCommit, key: repoKey & "/commit:" & commit.id,
            label: commit.description, id: commit.id, repo: repo)
      if repo.branches.len > 0:
        let group = GitNode(kind: gkBranchesGroup, key: repoKey & "/branches",
          label: "Branches", repo: repo)
        repoNode.add group
        for branch in repo.branches:
          if branch.len > 0:
            group.add GitNode(kind: gkBranch, key: repoKey & "/branch:" & branch,
              label: branch, id: branch, repo: repo)

    view.nodesByKey.clear()
    view.selectableNodes.setLen(0)
    view.registerNode(root)
    view.treeRoot = root

  proc syncRepos(view: GitUiView) =
    if view.vcsService == nil:
      return
    var repos: seq[RepoState]
    for vcs in view.vcsService.versionControlSystems:
      var found: RepoState = nil
      for repo in view.repos:
        if repo.vcs == vcs:
          found = repo
          break
      repos.add if found != nil: found else: RepoState(vcs: vcs)
    var changed = repos.len != view.repos.len or view.treeRoot == nil
    if not changed:
      for i, repo in repos:
        if repo != view.repos[i]:
          changed = true
          break
    view.repos = repos
    if changed:
      view.rebuildTree()

  proc selectedNode(view: GitUiView): GitNode =
    if view.selectedKey in view.nodesByKey:
      return view.nodesByKey[view.selectedKey]
    return nil

  proc currentRepo(view: GitUiView): RepoState =
    if view.contextRepo != nil:
      return view.contextRepo
    let selected = view.selectedNode()
    if selected != nil and selected.repo != nil:
      return selected.repo
    if view.repos.len > 0:
      return view.repos[0]
    return nil

  proc select(view: GitUiView, node: GitNode) =
    view.selectedKey = node.key
    view.requestRender()

  proc refreshStatusAsync(self: GitUiView) {.async: (raises: []).} =
    if self.vcsService == nil:
      return
    for vcs in self.vcsService.versionControlSystems:
      vcs.updateStatus()
    self.requestRender()
    # updateStatus runs in the background and doesn't report completion.
    try:
      await sleepAsync(chronos.milliseconds(300))
    except CancelledError:
      return
    self.requestRender()

  proc refreshBranchesAsync(self: GitUiView, repo: RepoState) {.async: (raises: []).} =
    if repo.vcs.name != "Git":
      return
    repo.branches = @["HEAD"] & await repo.vcs.getBranches()
    self.rebuildTree()
    self.requestRender()

  proc refreshCommitsAsync(self: GitUiView, repo: RepoState) {.async: (raises: []).} =
    var commits: seq[VCSCommitInfo] = @[]
    let stashesFut = repo.vcs.getStashes(5)
    let commitsFut = repo.vcs.getCommitHistory(10)
    try:
      await allFutures(stashesFut, commitsFut)
      for stash in stashesFut.read:
        commits.add VCSCommitInfo(
          id: stash.id,
          description: stash.description,
          date: stash.date,
          author: stash.author,
        )
      for commit in commitsFut.read:
        commits.add commit
    except CatchableError:
      return
    repo.commits = commits
    self.rebuildTree()
    self.requestRender()

  proc refreshChangelistsAsync(self: GitUiView, repo: RepoState) {.async: (raises: []).} =
    try:
      repo.changelists = await repo.vcs.getChangedFiles()
    except CatchableError as e:
      log lvlError, &"Failed to get changed files: {e.msg}"
    self.rebuildTree()
    self.requestRender()

  proc refreshRepoAsync(self: GitUiView, repo: RepoState) {.async: (raises: []).} =
    await self.refreshBranchesAsync(repo)
    await self.refreshCommitsAsync(repo)
    await self.refreshChangelistsAsync(repo)

  proc refreshAllAsync(self: GitUiView) {.async: (raises: []).} =
    self.syncRepos()
    let status = self.refreshStatusAsync()
    for repo in self.repos:
      await self.refreshRepoAsync(repo)
    await status

  proc getGitUiViewEventHandler(self: GitUiView, context: string): EventHandler =
    let events = getServiceChecked(EventHandlerService)
    if context notin self.eventHandlers:
      var eventHandler: EventHandler
      assignEventHandler(eventHandler, events.getEventHandlerConfig(context)):
        onAction:
          if getServiceChecked(CommandService).executeCommand(action & " " & arg, false).isSome:
            Handled
          else:
            Ignored
        onInput:
          Ignored

      self.eventHandlers[context] = eventHandler
      return eventHandler

    return self.eventHandlers[context]

  proc getGitUiViewEventHandlers(self: GitUiView, inject: Table[string, EventHandler]): seq[EventHandler] =
    # While an inline message box has focus it receives all regular input instead of the keybindings.
    if self.platform.nui.focusedNode != noneNodeId() and self.platform.nui.focusedNode in self.messageInputNodes:
      if self.messageInputHandler == nil:
        let settings = ConfigStore.new("git-ui-message-input", "", settings = %%*{
          "input.gitui.message-input.consume-all-input": true})
        let config = EventHandlerConfig(context: "gitui.message-input", settings: settings)
        assignEventHandler(self.messageInputHandler, config):
          discard
      return @[self.messageInputHandler]
    result.add self.getGitUiViewEventHandler("gitui")
    if self.editCommit and self.commitEditor != nil:
      result.add self.commitEditor.getEventHandlers(inject)
      result.add self.getGitUiViewEventHandler("gitui.message")

  proc stageGitFile(view: GitUiView, repo: RepoState,
      file: VCSFileInfo) {.async: (raises: []).} =
    let message = if file.stagedStatus != None:
      await repo.vcs.unstageFile(file.path)
    else:
      await repo.vcs.stageFile(file.path)
    view.setMessage(message)
    await view.refreshChangelistsAsync(repo)

  proc revertGitFile(view: GitUiView, repo: RepoState,
      file: VCSFileInfo, confirm: bool) {.async: (raises: []).} =
    if confirm:
      let choice = await getServiceChecked(LayoutService).prompt(
        @["Cancel", "Revert"], "Discard changes to " & file.path & "?")
      if choice != "Revert".some:
        return
    let message = await repo.vcs.revertFile(file.path)
    view.setMessage(message)
    await view.refreshChangelistsAsync(repo)

  proc stageChangelist(view: GitUiView, repo: RepoState, changelist: VCSChangelist,
      stage: bool) {.async: (raises: []).} =
    if repo.vcs.name == "Git":
      let res = await (if stage: repo.vcs.stageAll() else: repo.vcs.unstageAll())
      if res.message.len > 0:
        if res.success:
          view.setMessage(res.message)
        else:
          view.setError(res.message)
    else:
      for file in changelist.files:
        discard await (if stage: repo.vcs.stageFile(file.path) else: repo.vcs.unstageFile(file.path))
    await view.refreshChangelistsAsync(repo)

  proc gitRowMetrics(b: var UiBuilder): tuple[height: float32, layout: UiTextLayoutOptions] =
    result.height = if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 14.0'f32
    if b.backendType != UiBackendType.Terminal:
      # Integer line height and baseline so icons and text snap to the same pixels.
      let textStyle = b.themeTextStyle(UiStyleIndexDefaultText)[]
      let metrics = b.getTextArrangement("M", textStyle.fontId, textStyle.fontSize, -1.0'f32, {})
      result.height = max(14.0'f32, ceil(metrics.ascent - metrics.descent))
      result.layout = UiTextLayoutOptions(lineHeight: result.height,
        baseline: round(metrics.ascent + (result.height - (metrics.ascent - metrics.descent)) * 0.5'f32))

  proc gitIcon(b: var UiBuilder, svgSource, fallback: string, tint: UiColor,
      rowHeight: float32, iconSize = 14.0'f32) =
    b.node:
      discard b.flex(0, 0)
      if b.backendType == UiBackendType.Terminal:
        discard b.size(1, 1).alignCenter().textStyleIndex(int(UiStyleIndexMutedText))
        discard b.text(fallback)
      else:
        discard b.size(iconSize, rowHeight)
        b.node:
          discard b.position(0, floor((rowHeight - iconSize) * 0.5'f32))
          if not b.svg(svgSource, iconSize, iconSize, tint, pixelSnap = true):
            discard b.text(fallback)

  proc statusColor(b: var UiBuilder, status: VCSFileStatus): UiColor =
    let index = case status
      of Added, Untracked: UiStyleIndexTerminalAnsiGreenText
      of Deleted: UiStyleIndexTerminalAnsiRedText
      else: UiStyleIndexTerminalAnsiYellowText
    b.themeTextStyle(index)[].textColor

  template withRepo(view: GitUiView, repo: RepoState, body: untyped) =
    view.contextRepo = repo
    body
    view.contextRepo = nil

  proc startMessageEdit(view: GitUiView, repo: RepoState, commitOnSave = false) {.gcsafe, raises: [].}

  proc autoExpand(view: GitUiView, b: var UiBuilder, cursor: TreeCursor, node: GitNode) =
    # The tree table keeps a single pending expansion, so request one node per frame.
    if node.key notin view.autoExpanded and not view.expandRequested:
      view.expandRequested = true
      view.autoExpanded.incl node.key
      discard b.requestTreeTableExpand(cursor)
      view.requestRender()

  proc renderRepoRow(view: GitUiView, b: var UiBuilder, cursor: TreeCursor, gnode: GitNode) =
    let repo = gnode.repo
    let repoLabel = gnode.label
    view.autoExpand(b, cursor, gnode)
    let terminal = b.backendType == UiBackendType.Terminal
    b.layoutVertical("git-ui-repo"):
      discard b.fitY().backendGap(3)
      var buttonClicked = false
      b.node("git-ui-repo-header"):
        discard b.fillX().fitY().flexLayout().alignItems(FlexAlignCenter).backendGap(2)
        let headerClicked = b.wasClicked(includeChildren = true)
        let metrics = b.gitRowMetrics()
        b.node:
          discard b.fitY().flex(1, 1, 0).maskChildren().textStyleIndex(int(UiStyleIndexDefaultText))
          discard b.text(repoLabel)
        let status = parseRepoStatus(repo.vcs.status)
        let tint = b.themeTextStyle(UiStyleIndexMutedText)[].textColor
        if status.branch.len > 0:
          b.gitIcon(GitBranchIcon, "⎇", tint, metrics.height, 12.0'f32)
          b.node:
            discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexSmallText))
              .text(status.branch & (if repo.changelists.len > 0: "*" else: ""))
        if status.hasCounts:
          b.node("git-ui-pull"):
            let pullHovered = b.wasHovered()
            discard b.fit().flex(0, 0).backendPadding(2)
              .cornerRadius(3).noChildHover()
              .textStyleIndex(int(UiStyleIndexSmallText))
              .text(&"{status.behind}↓ {status.ahead}↑")
            if pullHovered:
              discard b.fillBackground().backgroundColor(b.themeStyle(UiStyleIndexButtonHover)[].fillColor)
                .textColor(b.themeTextStyle(UiStyleIndexButtonHoverText)[].textColor)
            if b.wasClicked():
              buttonClicked = true
              view.withRepo(repo):
                view.gitUiSyncRepo()
        if b.smallIconButton("Refresh", GitRefreshIcon, "⟳", GitActionIconSize, GitActionButtonWidth, metrics.height):
          buttonClicked = true
          asyncSpawn view.refreshStatusAsync()
          asyncSpawn view.refreshRepoAsync(repo)
        if b.smallIconButton("More actions", GitMoreIcon, "…", GitActionIconSize + 4, GitActionButtonWidth, metrics.height):
          buttonClicked = true
          let mouse = b.frameCtx.input.mouse
          view.menuRepo = repo
          view.menuX = max(0.0'f32, mouse.x - 120.0'f32)
          view.menuY = mouse.y + 10.0'f32
          view.actionsMenuOpen = true
          view.requestRender()
        if headerClicked and not buttonClicked:
          discard b.requestTreeTableToggle(cursor)

      if b.isTreeTableExpanded(cursor):
        let root = repo.vcs.root
        discard view.messages.hasKeyOrPut(root, "")
        var submitted = false
        let fieldIndex = b.nodes.len
        submitted = b.textBox(view.messages[root], "Message (Ctrl+Enter to commit)",
          flags = {TextBoxWrap, TextBoxFillX, TextBoxFitY},
          ctrlEnterBehavior = TextBoxEnterBehavior.Submit) == TextBoxResult.Submitted
        let fieldId = b.nodes[fieldIndex].id
        view.messageInputNodes.add fieldId
        # The tree row focuses itself when clicked (including children), which would steal focus from the box.
        if view.focusMessageRepo == repo or b.wasPressed(fieldId, includeChildren = true, indexHint = fieldIndex) or
            b.wasClicked(fieldId, includeChildren = true, indexHint = fieldIndex):
          view.focusMessageRepo = nil
          discard b.requestFocus(fieldId)
        if submitted:
          view.withRepo(repo):
            view.gitUiCommit()
        var stagedCount = 0
        for changelist in repo.changelists:
          if changelist.id == "staged":
            stagedCount = changelist.files.len
        b.node("git-ui-commit-button"):
          let hovered = b.wasHovered()
          discard b.fillX().fitY().alignCenter().backendPadding(3).cornerRadius(3).fillBackground()
            .backgroundColor(b.themeStyle(if hovered: UiStyleIndexButtonHover else: UiStyleIndexButton)[].fillColor)
            .textStyleIndex(int(UiStyleIndexButtonText)).text("Commit (" & $stagedCount & ")")
          if b.wasClicked():
            view.withRepo(repo):
              view.gitUiCommit()

  proc renderChangelistRow(view: GitUiView, b: var UiBuilder, cursor: TreeCursor, gnode: GitNode) =
    view.autoExpand(b, cursor, gnode)
    let hovered = b.wasHovered(includeChildren = true)
    let rowClicked = b.wasClicked(includeChildren = true)
    var buttonClicked = false
    b.node("git-ui-changelist"):
      discard b.fitY().flexLayout().alignItems(FlexAlignCenter).backendGap(4)
      let metrics = b.gitRowMetrics()
      b.node:
        discard b.fitY().flex(1, 1, 0).maskChildren().textStyleIndex(int(UiStyleIndexDefaultText))
          .text(gnode.label)
      let stagedList = gnode.id == "staged"
      if hovered and (stagedList or gnode.id == "working"):
        if b.smallIconButton(if stagedList: "Unstage All" else: "Stage All",
            if stagedList: GitUnstageIcon else: GitStageIcon, if stagedList: "−" else: "＋",
            GitActionIconSize, GitActionButtonWidth, metrics.height):
          buttonClicked = true
          for changelist in gnode.repo.changelists:
            if changelist.id == gnode.id:
              asyncSpawn view.stageChangelist(gnode.repo, changelist, not stagedList)
      b.node:
        discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexSmallText)).text($gnode.children.len)
    if rowClicked and not buttonClicked:
      discard b.requestTreeTableToggle(cursor)

  proc renderFileRow(view: GitUiView, b: var UiBuilder, cursor: TreeCursor, gnode: GitNode) =
    let file {.cursor.} = gnode.file
    let selected = gnode.key == view.selectedKey
    let hovered = b.wasHovered(includeChildren = true)
    let rowClicked = b.wasClicked(includeChildren = true)
    if selected:
      discard b.fillBackground().backgroundColor(b.themeStyle(UiStyleIndexMenuItemSelected)[].fillColor)
    var actionClicked = false
    b.node("git-ui-file"):
      discard b.fitY().flexLayout().alignItems(FlexAlignCenter).backendGap(4)
      let metrics = b.gitRowMetrics()
      # Untracked directories (e.g. nested repositories) end with a separator.
      let trimmedPath = file.path.strip(leading = false, chars = {'/', '\\'})
      let isDirectory = trimmedPath.len < file.path.len
      let name = if isDirectory: trimmedPath.extractFilename & "/" else: file.path.extractFilename
      let icon = fileIcon(name, isDirectory)
      b.gitIcon(icon, if isDirectory: "📁" else: "📄",
        fileIconColor(icon, b.themeTextStyle(UiStyleIndexMutedText)[].textColor), metrics.height)
      b.node:
        discard b.fit().flex(0, 1).maskChildren().textStyleIndex(int(if selected:
          UiStyleIndexMenuItemSelectedText else: UiStyleIndexDefaultText)).text(name)
      let directory = relativeDirectory(gnode.repo.vcs.root, trimmedPath)
      b.node:
        discard b.fitY().flex(1, 1, 0).maskChildren().textStyleIndex(int(UiStyleIndexSmallText))
        if directory.len > 0:
          discard b.textColor(b.themeTextStyle(UiStyleIndexMutedText)[].textColor).text(directory)
      b.layoutHorizontal("git-ui-file-right"):
        discard b.fit().flex(0, 0).backendGap(1)
        if hovered:
          if b.smallIconButton("Revert", GitRevertIcon, "↶", GitActionIconSize, GitActionButtonWidth, metrics.height):
            actionClicked = true
            asyncSpawn view.revertGitFile(gnode.repo, file, confirm = true)
          let staged = file.stagedStatus != None
          if b.smallIconButton(if staged: "Unstage" else: "Stage",
              if staged: GitUnstageIcon else: GitStageIcon, if staged: "−" else: "＋",
              GitActionIconSize, GitActionButtonWidth, metrics.height):
            actionClicked = true
            asyncSpawn view.stageGitFile(gnode.repo, file)
        let status = if file.stagedStatus != None: file.stagedStatus else: file.unstagedStatus
        b.node:
          discard b.size(b.backendSpacing(GitActionButtonWidth, 2.0'f32), metrics.height).alignCenter()
            .textStyleIndex(int(UiStyleIndexSmallText)).text($status)
          discard b.textColor(b.statusColor(status))
    if rowClicked and not actionClicked:
      view.select(gnode)
      view.gitUiDiffSelected()

  proc renderGroupRow(view: GitUiView, b: var UiBuilder, cursor: TreeCursor, gnode: GitNode) =
    let rowClicked = b.wasClicked(includeChildren = true)
    b.node("git-ui-group"):
      discard b.fitY().flexLayout().alignItems(FlexAlignCenter).backendGap(4)
      b.node:
        discard b.fitY().flex(1, 1, 0).maskChildren().textStyleIndex(int(UiStyleIndexDefaultText))
          .text(gnode.label)
      b.node:
        discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexSmallText)).text($gnode.children.len)
    if rowClicked:
      discard b.requestTreeTableToggle(cursor)

  proc renderCommitRow(view: GitUiView, b: var UiBuilder, cursor: TreeCursor, gnode: GitNode) =
    let selected = gnode.key == view.selectedKey
    let rowClicked = b.wasClicked(includeChildren = true)
    let rowDoubleClicked = b.wasDoubleClicked(includeChildren = true)
    if selected:
      discard b.fillBackground().backgroundColor(b.themeStyle(UiStyleIndexMenuItemSelected)[].fillColor)
    b.node("git-ui-commit"):
      discard b.fitY().flexLayout().alignItems(FlexAlignCenter).backendGap(4)
      b.node:
        discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexSmallText)).text(gnode.id)
      b.node:
        discard b.fitY().flex(1, 1, 0).maskChildren().textStyleIndex(int(if selected:
          UiStyleIndexMenuItemSelectedText else: UiStyleIndexDefaultText)).text(gnode.label)
    if rowClicked:
      view.select(gnode)
    if rowDoubleClicked:
      view.gitUiShowRevisionFiles(gnode)

  proc renderBranchRow(view: GitUiView, b: var UiBuilder, cursor: TreeCursor, gnode: GitNode) =
    let selected = gnode.key == view.selectedKey
    let rowClicked = b.wasClicked(includeChildren = true)
    if selected:
      discard b.fillBackground().backgroundColor(b.themeStyle(UiStyleIndexMenuItemSelected)[].fillColor)
    b.node("git-ui-branch"):
      discard b.fitY().maskChildren().textStyleIndex(int(if selected:
        UiStyleIndexMenuItemSelectedText else: UiStyleIndexDefaultText)).text(gnode.label)
    if rowClicked:
      view.select(gnode)

  proc renderGitRow(b: var UiBuilder, cursor: TreeCursor, index: int) {.nimcall, gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      try:
        let view = gitUiViewInstance
        let node = GitTreeCursor(cursor).node
        case node.kind
        of gkRepo: view.renderRepoRow(b, cursor, node)
        of gkChangelist: view.renderChangelistRow(b, cursor, node)
        of gkFile: view.renderFileRow(b, cursor, node)
        of gkCommitsGroup, gkBranchesGroup: view.renderGroupRow(b, cursor, node)
        of gkCommit: view.renderCommitRow(b, cursor, node)
        of gkBranch: view.renderBranchRow(b, cursor, node)
        of gkRoot: discard
      except:
        discard

  proc applyNode(cursor: GitTreeCursor, node: GitNode) =
    cursor.node = node
    cursor.fieldName = node.label
    cursor.path = node.path
    cursor.index = node.index

  proc cursorAt(node: GitNode): GitTreeCursor =
    result = GitTreeCursor()
    result.applyNode(node)

  method clone(cursor: GitTreeCursor): TreeCursor =
    result = GitTreeCursor(node: cursor.node)
    result.fieldName = cursor.fieldName
    result.path = cursor.path
    result.index = cursor.index

  method cursorKey(cursor: GitTreeCursor): string =
    cursor.node.key

  method childCount(cursor: GitTreeCursor): int =
    cursor.node.children.len

  method enterChild(cursor: GitTreeCursor): bool =
    if cursor.node.children.len == 0:
      return false
    cursor.applyNode(cursor.node.children[0])
    true

  method exitChild(cursor: GitTreeCursor): bool =
    if cursor.node.parent == nil:
      return false
    cursor.applyNode(cursor.node.parent)
    true

  proc moveBy(cursor: GitTreeCursor, count: int): bool =
    let parent = cursor.node.parent
    if parent == nil:
      return false
    let target = cursor.node.index + count
    if target < 0 or target >= parent.children.len:
      return false
    cursor.applyNode(parent.children[target])
    true

  method moveNext(cursor: GitTreeCursor, count: int = 1): bool =
    cursor.moveBy(count)

  method movePrev(cursor: GitTreeCursor, count: int = 1): bool =
    cursor.moveBy(-count)

  proc renderGitUiNui*(self: GitUiView, nui: var UiBuilder) {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      let input = nui.frameCtx.input
      let messageInputFocused = nui.focusedNode != noneNodeId() and
        nui.focusedNode in self.messageInputNodes
      let dirty = self.dirty or (messageInputFocused and
        (input.textInput.len > 0 or input.keysPressed != {} or
          input.keysRepeated != {} or input.keysReleased != {}))
      self.resetDirty()
      self.expandRequested = false
      self.syncRepos()
      if self.lastUpdate == 0:
        self.lastUpdate = 1
        asyncSpawn self.refreshAllAsync()

      template menuLabel(label: string) =
        nui.node:
          discard nui.fillX().fitY().backendPadding(1)
            .textStyleIndex(int(UiStyleIndexLabelText)).text(label)

      template menuCommand(label: string, action: untyped) =
        nui.menuItem:
          nui.node:
            discard nui.fillX().fitY().backendPadding(1)
              .textStyleIndex(int(UiStyleIndexMenuItemText)).text(label)
        do:
          discard
        do:
          self.actionsMenuOpen = false
          self.withRepo(self.menuRepo):
            action

      nui.viewPanel("git-ui", self.active, true,
          getServiceChecked(ConfigService).runtime,
          ViewPanelOptions(padding: 4, cacheSubtree: true, cacheDirty: dirty)
            .withViewActions(getServiceChecked(LayoutService), self)):
        nui.node:
          discard nui.fit().textStyleIndex(int(UiStyleIndexHeaderText))
            .text("Git")
      do:
        self.messageInputNodes.setLen(0)
        if nui.wasClicked(includeChildren = true):
          getServiceChecked(LayoutService).tryActivateView(self)

        nui.menu(self.actionsMenuOpen, self.menuX, self.menuY):
          menuLabel("Repository")
          menuCommand("Refresh", self.gitUiRefresh())
          menuCommand("Push", self.gitUiPush())
          menuCommand("Pull", self.gitUiPull())
          menuCommand("Fetch", self.gitUiFetch())
          menuCommand("Stash", self.gitUiStash())
          menuCommand("Stash Pop", self.gitUiStashPop())
          menuCommand("Reset Soft", self.gitUiResetSoft())

          menuLabel("Commit")
          menuCommand("Commit", self.gitUiCommit())
          menuCommand("Amend", self.gitUiCommitAmend())
          if self.editCommit:
            menuCommand("Cancel Message Edit", self.gitUiCommitEditCancel())
            menuCommand("Confirm Message Edit", self.gitUiCommitEditConfirm())
          else:
            menuCommand("Edit Message", self.gitUiCommitEditStart())

          menuLabel("Changes")
          menuCommand("Stage All", self.gitUiStageAll())
          menuCommand("Stage", self.gitUiStageSelected())
          menuCommand("Unstage", self.gitUiUnstageSelected())
          menuCommand("Revert", self.gitUiRevertSelected())
          menuCommand("Diff", self.gitUiDiffSelected())

          menuLabel("Branches")
          menuCommand("Checkout Selected", self.gitUiSwitchBranch())

        nui.layoutVertical("git-ui-tree"):
          discard nui.fillX().fillY()
          if self.treeRoot != nil and self.repos.len > 0:
            var options = defaultTreeTableOptions()
            options.columns = @[tableColumnFill()]
            options.hideRoot = true
            options.showIndentationLines = true
            options.highlightHoveredRow = true
            options.expandCollapseButtons = false
            options.indentationStep = 12.0'f32
            nui.treeTable(self.treeState, cursorAt(self.treeRoot), options, renderGitRow)
          else:
            nui.node:
              discard nui.fit().textStyleIndex(int(UiStyleIndexMutedText))
                .text("No repository")

  proc kind(self: GitUiView): string = "gitui"
  proc desc(self: GitUiView): string = "GitUi"
  proc display(self: GitUiView): string = "GitUi"
  proc copy(self: GitUiView): View = self
  proc saveLayout(self: GitUiView, discardedViews: HashSet[Id]): JsonNode =
    result = newJObject()
    result["kind"] = "gitui".toJson

  proc saveState(self: GitUiView): JsonNode =
    result = newJObject()
    result["kind"] = "gitui".toJson

  proc newGitUiView*(): GitUiView =
    result = GitUiView(treeState: newTreeTable(TreeCursor()))
    result.renderNuiImpl = proc(view: View, nui: var UiBuilder) {.gcsafe, raises: [].} =
      renderGitUiNui(view.GitUiView, nui)

    result.getEventHandlersImpl = proc(self: View, inject: Table[string, EventHandler]): seq[EventHandler] =
      getGitUiViewEventHandlers(self.GitUiView, inject)

    result.getActiveEditorImpl = proc(self: View): Option[DocumentEditor] =
      let gitUiView = self.GitUiView
      if gitUiView.editCommit and gitUiView.commitEditor != nil:
        return gitUiView.commitEditor.some
      return DocumentEditor.none

    result.kindImpl = proc(self: View): string = kind(self.GitUiView)
    result.descImpl = proc(self: View): string = desc(self.GitUiView)
    result.displayImpl = proc(self: View): string = display(self.GitUiView)
    result.copyImpl = proc(self: View): View = copy(self.GitUiView)
    result.saveLayoutImpl = proc(self: View, discardedViews: HashSet[Id]): JsonNode = saveLayout(self.GitUiView, discardedViews)
    result.saveStateImpl = proc(self: View): JsonNode = saveState(self.GitUiView)

  proc delayedInit(view: GitUiView) {.async: (raises: []).} =
    view.commitDoc = view.editors.createDocument("text", ".git-commit-message", load = false, %%*{"createLanguageServer": false})
    view.commitDoc.usage = "git-commit-message"
    view.commitEditor = view.editors.createEditorForDocument(view.commitDoc, %%*{"usage": "git-commit-message"}).get(nil)
    if view.commitEditor != nil:
      if view.commitEditor.getConfigComponent().getSome(config):
        config.set("text.disable-completions", true)
        config.set("ui.line-numbers", "none")
        config.set("ui.whitespace-char", " ")
        config.set("text.cursor-margin", 0)
        config.set("text.disable-scrolling", true)
        config.set("text.default-mode", "vim.insert")
        config.set("text.highlight-matches.enable", false)
      view.commitEditor.renderHeader = false
      discard view.commitEditor.onMarkedDirty.subscribe proc() =
        view.markDirty()
        view.platform.requestRender()

  # Runs a VCS operation for `repo`; `onComplete` runs after it succeeded.
  template runVcsAsync(view: GitUiView, repo: RepoState, operation: untyped, onComplete: untyped): untyped =
    if repo == nil:
      view.setError("No git repository found")
      return
    proc vcsTask() {.async: (raises: []).} =
      let res = await operation
      if not res.success:
        view.setError(if res.message.len > 0: res.message else: "Command failed")
        return
      if res.message != "":
        view.setMessage(res.message)
      onComplete
    asyncSpawn vcsTask()

  proc gitUiToggle(view: GitUiView) =
    let layout = getServiceChecked(LayoutService)
    if layout.isViewVisible(view):
      layout.closeView(view, keepHidden = false, restoreHidden = false)
    else:
      layout.addView(view, slot = "#small-left", focus = true)
      asyncSpawn view.refreshAllAsync()
      view.requestRender()

  proc moveSelection(view: GitUiView, delta: int) =
    if view.selectableNodes.len == 0:
      return
    var index = -1
    for i, node in view.selectableNodes:
      if node.key == view.selectedKey:
        index = i
        break
    index = if index < 0:
      (if delta > 0: 0 else: view.selectableNodes.high)
    else:
      clamp(index + delta, 0, view.selectableNodes.high)
    view.selectedKey = view.selectableNodes[index].key
    view.requestRender()
    view.platform.requestRender()

  proc gitUiCursorDown(view: GitUiView) =
    view.moveSelection(1)

  proc gitUiCursorUp(view: GitUiView) =
    view.moveSelection(-1)

  proc gitUiPush(view: GitUiView) =
    if view.editCommit:
      view.setError("Finish editing first")
      return
    let repo = view.currentRepo()
    view.runVcsAsync(repo, repo.vcs.push()):
      view.setMessage("Pushed")
      asyncSpawn view.refreshStatusAsync()

  proc gitUiPull(view: GitUiView) =
    if view.editCommit:
      view.setError("Finish editing first")
      return
    let repo = view.currentRepo()
    view.runVcsAsync(repo, repo.vcs.pull()):
      view.setMessage("Pulled")
      asyncSpawn view.refreshStatusAsync()
      asyncSpawn view.refreshRepoAsync(repo)

  proc gitUiSyncRepo(view: GitUiView) =
    let repo = view.currentRepo()
    if repo == nil:
      view.setError("No git repository found")
      return
    let status = parseRepoStatus(repo.vcs.status)
    if status.behind > 0:
      view.gitUiPull()
    elif status.ahead > 0:
      view.gitUiPush()
    else:
      view.setMessage("Nothing to pull or push")

  proc gitUiStash(view: GitUiView) =
    if view.editCommit:
      view.setError("Finish editing first")
      return
    let repo = view.currentRepo()
    view.runVcsAsync(repo, repo.vcs.stash()):
      asyncSpawn view.refreshStatusAsync()
      asyncSpawn view.refreshChangelistsAsync(repo)

  proc gitUiStashPop(view: GitUiView) =
    if view.editCommit:
      view.setError("Finish editing first")
      return
    let repo = view.currentRepo()
    view.runVcsAsync(repo, repo.vcs.stashPop()):
      asyncSpawn view.refreshStatusAsync()
      asyncSpawn view.refreshChangelistsAsync(repo)

  proc commitRepo(view: GitUiView, repo: RepoState, message: string, amend = false) =
    view.runVcsAsync(repo, repo.vcs.commit(message, amend)):
      view.messages.del(repo.vcs.root)
      asyncSpawn view.refreshStatusAsync()
      asyncSpawn view.refreshCommitsAsync(repo)
      asyncSpawn view.refreshChangelistsAsync(repo)
      view.requestRender()

  proc startMessageEdit(view: GitUiView, repo: RepoState, commitOnSave = false) =
    view.focusMessageRepo = repo
    view.requestRender()

  proc gitUiSetCommitMessage(view: GitUiView, root, message: string) {.raises: [ValueError].} =
    if root.len == 0:
      raise newException(ValueError, "Repository root is required")
    if '\0' in message:
      raise newException(ValueError, "Commit message must not contain NUL")
    view.syncRepos()
    let normalized = view.vcsService.vfs.normalize(root)
    var target: RepoState
    for repo in view.repos:
      if repo.vcs.name == "Git" and cmpPaths(view.vcsService.vfs.normalize(repo.vcs.root), normalized) == 0:
        target = repo
        break
    if target == nil:
      raise newException(ValueError, "Repository is not open in Nev: " & root)
    if view.editCommit and view.editRepo == target:
      raise newException(ValueError, "Finish editing the commit message first")
    view.messages[target.vcs.root] = message
    view.setMessage("Commit message updated")
    view.requestRender()

  proc gitUiCommit(view: GitUiView) =
    let repo = view.currentRepo()
    if repo == nil:
      view.setError("No git repository found")
      return
    if view.editCommit:
      if view.editRepo == repo:
        view.commitOnMessageSave = true
        view.gitUiCommitEditConfirm()
      else:
        view.setError("Finish editing first")
      return
    let msg = view.messages.getOrDefault(repo.vcs.root)
    if msg.strip().len == 0:
      view.startMessageEdit(repo)
      view.setError("No commit message specified")
      return
    view.commitRepo(repo, msg.strip())

  proc gitUiCommitAmend(view: GitUiView) =
    if view.editCommit:
      view.setError("Finish editing first")
      return
    let repo = view.currentRepo()
    if repo == nil:
      view.setError("No git repository found")
      return
    let msg = view.messages.getOrDefault(repo.vcs.root).strip()
    view.commitRepo(repo, msg, amend = true)

  proc gitUiCommitEditStart(view: GitUiView) =
    let repo = view.currentRepo()
    if repo == nil:
      view.setError("No git repository found")
      return
    if view.editCommit and view.editRepo == repo:
      return
    view.startMessageEdit(repo)

  proc gitUiCommitEditCancel(view: GitUiView) =
    if not view.editCommit:
      return
    view.savedCommitMessage = ""
    view.editCommit = false
    view.editRepo = nil
    view.commitOnMessageSave = false
    view.setMessage("Edit cancelled")

  proc gitUiCommitEditConfirm(view: GitUiView) =
    if not view.editCommit:
      return
    let repo = view.editRepo
    let msg = view.commitMessage
    if repo != nil:
      view.messages[repo.vcs.root] = msg
    let commitNow = view.commitOnMessageSave
    view.savedCommitMessage = ""
    view.editCommit = false
    view.editRepo = nil
    view.commitOnMessageSave = false
    view.setMessage("Message updated")
    if commitNow and repo != nil:
      if msg.strip().len == 0:
        view.setError("No commit message specified")
      else:
        view.commitRepo(repo, msg.strip())

  proc gitUiSwitchBranch(view: GitUiView) =
    if view.editCommit:
      view.setError("Finish editing first")
      return
    let selected = view.selectedNode()
    if selected == nil or selected.kind notin {gkCommit, gkBranch}:
      view.setError("Select a commit or branch first")
      return
    let repo = selected.repo
    view.runVcsAsync(repo, repo.vcs.checkoutRevision(selected.id)):
      asyncSpawn view.refreshStatusAsync()
      asyncSpawn view.refreshRepoAsync(repo)

  proc gitUiFetch(view: GitUiView) =
    if view.editCommit:
      view.setError("Finish editing first")
      return
    let repo = view.currentRepo()
    view.runVcsAsync(repo, repo.vcs.fetch()):
      asyncSpawn view.refreshStatusAsync()

  proc gitUiResetSoft(view: GitUiView) =
    if view.editCommit:
      view.setError("Finish editing first")
      return
    let repo = view.currentRepo()
    view.runVcsAsync(repo, repo.vcs.resetSoft()):
      discard

  proc gitUiStageAll(view: GitUiView) =
    if view.editCommit:
      view.setError("Finish editing first")
      return
    let repo = view.currentRepo()
    view.runVcsAsync(repo, repo.vcs.stageAll()):
      asyncSpawn view.refreshStatusAsync()
      asyncSpawn view.refreshChangelistsAsync(repo)

  proc selectedFile(view: GitUiView): GitNode =
    let selected = view.selectedNode()
    if selected == nil or selected.kind != gkFile:
      view.setError("Select a file first")
      return nil
    return selected

  proc gitUiStageSelected(view: GitUiView) =
    let node = view.selectedFile()
    if node == nil:
      return
    if node.file.stagedStatus != None:
      view.setError("Already staged")
      return
    asyncSpawn view.stageGitFile(node.repo, node.file)

  proc gitUiUnstageSelected(view: GitUiView) =
    let node = view.selectedFile()
    if node == nil:
      return
    if node.file.stagedStatus == None:
      view.setError("Not staged")
      return
    asyncSpawn view.stageGitFile(node.repo, node.file)

  proc gitUiRevertSelected(view: GitUiView) =
    let node = view.selectedFile()
    if node == nil:
      return
    asyncSpawn view.revertGitFile(node.repo, node.file, confirm = false)

  proc startGitFileDiff(view: GitUiView, editor: DocumentEditor, repo: RepoState, file: VCSFileInfo) =
    let status = if file.stagedStatus != None: file.stagedStatus else: file.unstagedStatus
    if status in {Added, Untracked}:
      return
    let commands = editor.getCommandComponent().getOr:
      view.setError("Diff is not supported for this file's editor")
      return
    let revision = if file.stagedStatus == None: "staged" else: "HEAD"
    let diffPath = &"git://{repo.vcs.root.encodeUrl}/{revision}/{file.path}"
    commands.executeCommand(&"""start-diff {$(%diffPath)} true""")

  proc gitUiDiffSelected(view: GitUiView) {.raises: [], gcsafe.} =
    let layout = getServiceChecked(LayoutService)
    let commands = getServiceChecked(CommandService)
    let selected = view.selectedNode()
    if selected == nil:
      view.setError("Select a file first")
      return
    case selected.kind
    of gkFile:
      let file = selected.file
      let path = if file.stagedStatus in {VCSFileStatus.None, Added, Untracked}: file.path
        else: &"git://{selected.repo.vcs.root.encodeUrl}/staged/{file.path}"
      if layout.openFile(path).getSome(editor):
        view.startGitFileDiff(editor, selected.repo, file)
    of gkCommit:
      let path = &"git://{selected.repo.vcs.root.encodeUrl}/{selected.id}"
      discard commands.executeCommand(&"""explore-files {$(%path)} false true true 0.8""")
    else:
      view.setError("Select a file first")

  proc revisionFilesAsync(repo: RepoState, revision: string): Future[ItemList] {.async: (raises: []).} =
    let root = repo.vcs.root.encodeUrl
    var items = newSeq[FinderItem]()
    for path in await repo.vcs.getRevisionFiles(revision):
      let revisionPath = &"git://{root}/{revision}/{path}"
      let parentPath = &"git://{root}/{revision}^/{path}"
      items.add FinderItem(displayName: path, data: $(%*{"path": revisionPath, "diffTarget": parentPath}))
    return newItemList(items)

  proc gitUiShowRevisionFiles(view: GitUiView, node: GitNode) =
    let repo = node.repo
    let revision = node.id
    let root = repo.vcs.root.encodeUrl
    let source = newAsyncCallbackDataSource () => revisionFilesAsync(repo, revision)

    var builder = SelectorPopupBuilder()
    builder.scope = "git-revision-files".some
    builder.scaleX = 1
    builder.scaleY = 0.9
    builder.previewScale = 0.75
    builder.title.add &"{revision}: {node.label}"
    builder.finder = newFinder(source, filterAndSort = true).some
    builder.previewer = newFilePreviewer(view.vcsService.vfs, getServices()).some
    builder.handleItemConfirmed = proc(popup: ISelectorPopup, item: FinderItem): bool =
      discard getServiceChecked(LayoutService).openFile(&"git://{root}/{revision}/{item.displayName}")
      true

    discard getServiceChecked(LayoutService).pushSelectorPopup(builder)

  proc gitUiRefresh(view: GitUiView) =
    asyncSpawn view.refreshAllAsync()

  proc refreshRepositoryChanges(view: GitUiView) {.async: (raises: []).} =
    view.refreshing = true
    defer:
      view.refreshing = false
    while view.refreshPending:
      view.refreshPending = false
      await view.refreshAllAsync()
      view.requestRender()
      view.platform.requestRender()

  proc scheduleRepositoryRefresh(view: GitUiView) =
    view.refreshPending = true
    if not view.refreshing:
      view.refreshTask.reschedule()

  proc vcsForRoot(view: GitUiView, root: string): Option[VersionControlSystem] =
    if root.len == 0:
      return
    for vcs in view.vcsService.versionControlSystems:
      if vcs.root == root:
        return vcs.some

  proc watchablePaths(view: GitUiView, paths: seq[string],
      root: string, directories: bool = false): Future[seq[string]] {.async: (raises: []).} =
    let vfs = view.vcsService.vfs
    var candidates: seq[string]
    for path in paths:
      let path = vfs.normalize(path)
      if path.split('/').anyIt(it.toLowerAscii == ".git") or
          (directories and symlinkExists(vfs.localize(path))):
        continue
      candidates.add path
    let vcs = view.vcsForRoot(root)
    if vcs.isNone:
      return candidates
    # Bound pipe traffic, and use NUL delimiters for unusual folder names.
    for start in countup(0, candidates.high, 32):
      let batch = candidates[start .. min(start + 31, candidates.high)]
      var localPaths: seq[string]
      for path in batch:
        let kind = if directories: FileKind.Directory.some else: await vfs.getFileKind(path)
        localPaths.add vfs.localize(path) & (if kind == FileKind.Directory.some: "/" else: "")
      let checked = await vcs.get.checkIgnored(localPaths, directories)
      if checked.isNone:
        continue
      let ignored = checked.get.toHashSet
      for i, path in batch:
        if localPaths[i] notin ignored:
          result.add path

  proc watchRepositoryDirectory(view: GitUiView, path: string,
    rescan: bool = false, root: string = "") {.async: (raises: []).}

  proc watchCreatedDirectories(view: GitUiView, path: string,
      events: seq[PathEvent], root: string = "") {.async: (raises: []).} =
    # Registering watches inside a VFS callback would mutate its active iterator.
    try:
      await sleepAsync(chronos.milliseconds(1))
    except CancelledError as e:
      log lvlWarn, &"Cancelled Git repository watch update: {e.msg}"
      return
    for event in events:
      let changedPath = case event.action
        of FileEventAction.Create: path // event.name
        of FileEventAction.Rename: path // event.newName
        of FileEventAction.CreateSelf: path
        else: ""
      if changedPath.len > 0:
        let kind = await view.vcsService.vfs.getFileKind(changedPath)
        if kind == FileKind.Directory.some:
          let paths = await view.watchablePaths(@[changedPath], root, directories = true)
          for directory in paths:
            await view.watchRepositoryDirectory(directory, rescan = true, root = root)

  proc handleRepositoryChanges(view: GitUiView, path: string,
      events: seq[PathEvent], root: string = "") {.async: (raises: []).} =
    if events.len == 0:
      return
    await view.watchCreatedDirectories(path, events, root)
    var changedPaths: seq[string]
    for event in events:
      case event.action
      of FileEventAction.NonAction:
        discard
      of FileEventAction.Rename:
        changedPaths.add path // event.name
        changedPaths.add path // event.newName
      of FileEventAction.Modify:
        let changedPath = path // event.name
        # Windows reports parent directory writes too; child watches handle the actual files.
        let kind = await view.vcsService.vfs.getFileKind(changedPath)
        if kind != FileKind.Directory.some:
          changedPaths.add changedPath
      else:
        changedPaths.add path // event.name
    let relevantPaths = await view.watchablePaths(changedPaths.deduplicate(), root)
    if relevantPaths.len > 0:
      view.scheduleRepositoryRefresh()

  proc watchRepositoryDirectory(view: GitUiView, path: string,
      rescan: bool = false, root: string = "") {.async: (raises: []).} =
    let path = view.vcsService.vfs.normalize(path)
    let vfs = view.vcsService.vfs
    # Git roots are local; do not follow directory links outside the repository or into cycles.
    if path.extractFilename.toLowerAscii == ".git" or symlinkExists(vfs.localize(path)):
      return
    if path in view.repositoryWatches:
      if not rescan:
        return
    else:
      var handle = vfs.watch(path, proc(events: seq[PathEvent]) =
        asyncSpawn view.handleRepositoryChanges(path, events, root)
      )
      if not handle.isBound:
        log lvlError, &"Failed to watch Git repository directory '{path}'"
        return
      view.repositoryWatches[path] = handle
    let listing = await vfs.getDirectoryListing(path)
    let directories = await view.watchablePaths(
      listing.folders.mapIt(path // it), root, directories = true)
    for directory in directories:
      await view.watchRepositoryDirectory(directory, rescan, root)

  proc watchRepository(view: GitUiView, vcs: VersionControlSystem) =
    if vcs.name != "Git" or vcs.root.len == 0:
      return
    asyncSpawn view.watchRepositoryDirectory(vcs.root, root = vcs.root)
    view.scheduleRepositoryRefresh()

  include generated/git_ui_commands

  proc init_module_git_ui*() {.cdecl, exportc, dynlib.} =
    let services = getServices()
    if services == nil:
      log lvlWarn, "Failed to initialize init_module_git_ui: no services found"
      return

    let layout = services.getServiceChecked(LayoutService)
    let vcsService = services.getService(VCSService).getOr:
      log lvlWarn, "Failed to get VCSService for git_ui"
      return

    let events = getServiceChecked(EventHandlerService)
    let platform = services.getServiceChecked(PlatformService).platform

    gitUiViewInstance = newGitUiView()
    let view = gitUiViewInstance
    view.vcsService = vcsService
    view.themes = services.getServiceChecked(ThemeService)
    view.events = events
    view.editors = services.getServiceChecked(DocumentEditorService)
    view.platform = platform
    let session = services.getServiceChecked(SessionService)
    session.addSaveHandler "git-ui",
      proc(): JsonNode = view.saveGitUiSession(),
      proc(data: JsonNode) = view.loadGitUiSession(data)
    view.refreshTask = newDelayedTask(250, false, false,
      proc(): Future[void] {.async: (raises: []).} =
        await view.refreshRepositoryChanges()
    )
    discard vcsService.onVcsRegistered.subscribe proc(vcs: VersionControlSystem) =
      view.watchRepository(vcs)
    for vcs in vcsService.versionControlSystems:
      view.watchRepository(vcs)

    let eventService = getServiceChecked(EventService)
    eventService.listen(newId(), "app/initialized"):
      proc(event, payload: string) =
        asyncSpawn delayedInit(view)

    layout.addViewFactory "gitui", proc(config: JsonNode): View {.raises: [].} =
      return view

    registerCommands(getServiceChecked(CommandService))
