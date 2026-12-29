#use status_line input_handler
import std/[json, strutils, strformat]
import misc/[async_process, custom_async, custom_logger, util]
import service
from nuigi import UiBuilder

const currentSourcePath2 = currentSourcePath()
include module_base

{.push gcsafe.}
{.push raises: [].}

when implModule:
  import std/[times, math, tables, algorithm]
  import platform
  import status_line
  import custom_widgets
  import config_provider
  import core_settings
  import nuigi

  logCategory "copilot-usage"

  const
    refreshIntervalSeconds = 120.0
    gaugePath = "M3 16 A9 9 0 0 1 21 16 M12 16 L16 9 M6 19 H18"

  type
    CopilotUsageModel = object
      name: string
      grossCredits: float
      netCredits: float

    TooltipLineKind = enum
      tlText, tlMuted, tlSeparator, tlProgress, tlChart

    TooltipLine = object
      kind: TooltipLineKind
      text: string
      ratio: float
      values: seq[float]

    CopilotUsageState = ref object
      popupOpen: bool
      loading: bool
      loaded: bool
      error: string
      plan: string
      included: float
      used: float
      overageAllowed: bool
      overageUsed: float
      overageLimit: float
      resetDate: string
      models: seq[CopilotUsageModel]
      daily: seq[float]
      chartCumulative: bool
      fetchedAt: float

  proc num(n: JsonNode): float =
    if n != nil and n.kind in {JInt, JFloat}: n.getFloat() else: 0.0

  proc str(n: JsonNode): string =
    if n != nil and n.kind == JString: n.getStr() else: ""

  proc formatCredits(x: float): string =
    let n = int64(round(x))
    let digits = $abs(n)
    var grouped = ""
    for i, c in digits:
      if i > 0 and (digits.len - i) mod 3 == 0:
        grouped.add ','
      grouped.add c
    (if n < 0: "-" else: "") & grouped

  proc parseGhOutput(output, errOutput: string, path: string): JsonNode {.raises: [IOError].} =
    try:
      result = parseJson(output)
    except CatchableError:
      let detail = errOutput.strip()
      raise newException(IOError, if detail.len > 0: detail else: &"gh api {path} returned invalid JSON")

  proc dailyCopilotCredits(items: JsonNode, days: int): seq[float] =
    ## Sums Copilot credits per day of the month. Index 0 is the 1st of the month.
    result = newSeq[float](days)
    if items == nil or items.kind != JArray:
      return
    for item in items.items:
      if str(item{"product"}) != "copilot":
        continue
      let date = str(item{"date"})
      if date.len < 10:
        continue
      let day = try: date[8..9].parseInt except ValueError: 0
      if day >= 1 and day <= days:
        result[day - 1] += num(item{"quantity"})

  proc fetchCopilotUsage(state: CopilotUsageState) {.async: (raises: []).} =
    try:
      let configured = getServiceChecked(ConfigService).runtime.getCopilotUsageUsername().strip()
      let quotaFuture = runProcessAsyncOutput("gh", @["api", "copilot_internal/user"])
      var loginFuture: Future[tuple[output: string, err: string]]
      if configured.len == 0:
        loginFuture = runProcessAsyncOutput("gh", @["api", "user", "--jq", ".login"])

      let (userOutput, userErr) = await quotaFuture
      let user = parseGhOutput(userOutput, userErr, "copilot_internal/user")

      var login = configured
      if configured.len == 0:
        let (loginOutput, loginErr) = await loginFuture
        login = loginOutput.strip()
        if login.len == 0:
          raise newException(IOError, if loginErr.strip().len > 0: loginErr.strip() else: "gh did not return a user login")

      let today = now()
      let billingFuture = runProcessAsyncOutput("gh",
        @["api", &"users/{login}/settings/billing/ai_credit/usage"])
      let dailyFuture = runProcessAsyncOutput("gh",
        @["api", &"users/{login}/settings/billing/usage?year={today.year}&month={today.month.ord}"])

      let quota = user{"quota_snapshots", "premium_interactions"}
      let (billingOutput, billingErr) = await billingFuture
      let billing = parseGhOutput(billingOutput, billingErr, "users/*/settings/billing/ai_credit/usage")

      var daily: seq[float]
      try:
        let (dailyOutput, dailyErr) = await dailyFuture
        let report = parseGhOutput(dailyOutput, dailyErr, "users/*/settings/billing/usage")
        daily = dailyCopilotCredits(report{"usageItems"}, today.monthday.int)
      except CatchableError as e:
        log lvlWarn, &"Failed to fetch daily Copilot usage: {e.msg}"

      var byModel: Table[string, CopilotUsageModel]
      let items = billing{"usageItems"}
      if items != nil and items.kind == JArray:
        for item in items.items:
          let name = str(item{"model"})
          if name.len == 0:
            continue
          var entry = byModel.getOrDefault(name, CopilotUsageModel(name: name))
          entry.grossCredits += num(item{"grossQuantity"})
          entry.netCredits += num(item{"netQuantity"})
          byModel[name] = entry

      var models: seq[CopilotUsageModel]
      for model in byModel.values:
        if model.grossCredits > 0 or model.netCredits > 0:
          models.add model
      models.sort(proc(a, b: CopilotUsageModel): int =
        cmp(b.grossCredits, a.grossCredits))

      state.plan = str(user{"copilot_plan"})
      state.included = num(quota{"entitlement"})
      state.used = min(num(quota{"credits_used"}), state.included)
      state.overageAllowed = quota{"overage_permitted"} != nil and quota{"overage_permitted"}.getBool()
      state.overageUsed = num(quota{"overage_count"})
      state.overageLimit = num(quota{"overage_entitlement"})
      state.resetDate = str(user{"quota_reset_date_utc"})
      state.models = models
      state.daily = daily
      state.loaded = true
      state.error = ""
      state.fetchedAt = epochTime()
    except Exception as e:
      log lvlError, &"Failed to fetch Copilot usage: {e.msg}"
      state.error = e.msg
    finally:
      state.loading = false
      if getService(PlatformService).getSome(platform):
        platform.platform.requestRender()

  proc ratioOf(used, limit: float): float =
    if limit <= 0: 0.0 else: used / limit

  proc percentOf(used, limit: float): string =
    &"{ratioOf(used, limit) * 100:.0f}%"

  proc tooltipLines(state: CopilotUsageState): seq[TooltipLine] =
    if not state.loaded:
      if state.loading:
        return @[TooltipLine(kind: tlMuted, text: "Loading Copilot usage...")]
      return @[TooltipLine(kind: tlText, text: "Could not load Copilot usage:"),
        TooltipLine(kind: tlText, text: state.error),
        TooltipLine(kind: tlMuted, text: "See the docs section 'Copilot usage' to set up gh.")]

    result.add TooltipLine(kind: tlText, text: &"Plan: {state.plan}")
    result.add TooltipLine(kind: tlSeparator)
    result.add TooltipLine(kind: tlText, text: &"Included: {formatCredits(state.used)} / " &
      &"{formatCredits(state.included)} AIC ({percentOf(state.used, state.included)})")
    result.add TooltipLine(kind: tlProgress, ratio: ratioOf(state.used, state.included))
    let overage = if state.overageAllowed:
      &"Overage: {formatCredits(state.overageUsed)} / {formatCredits(state.overageLimit)} AIC " &
        &"({percentOf(state.overageUsed, state.overageLimit)})"
    else:
      "Overage: not permitted"
    result.add TooltipLine(kind: tlText, text: overage)
    if state.overageAllowed:
      result.add TooltipLine(kind: tlProgress, ratio: ratioOf(state.overageUsed, state.overageLimit))
    result.add TooltipLine(kind: tlText, text: &"Resets: {state.resetDate.split('T')[0]}")
    if state.daily.len > 0:
      result.add TooltipLine(kind: tlSeparator)
      result.add TooltipLine(kind: tlMuted,
        text: if state.chartCumulative: "Cumulative usage this month" else: "Daily usage this month")
      result.add TooltipLine(kind: tlChart, values: state.daily)
    if state.models.len > 0:
      result.add TooltipLine(kind: tlSeparator)
      result.add TooltipLine(kind: tlText, text: "Models this month (net / gross AIC)")
      for model in state.models:
        result.add TooltipLine(kind: tlText,
          text: &"{model.name}: {formatCredits(model.netCredits)} / {formatCredits(model.grossCredits)}")
    result.add TooltipLine(kind: tlSeparator)
    if state.loading:
      result.add TooltipLine(kind: tlMuted, text: "Refreshing...")
    elif state.error.len > 0:
      result.add TooltipLine(kind: tlMuted, text: &"Last refresh failed: {state.error}")
    else:
      let time = fromUnixFloat(state.fetchedAt).local.format("HH:mm:ss")
      result.add TooltipLine(kind: tlMuted, text: &"Updated {time}")

  proc renderCopilotUsage(state: CopilotUsageState, nui: var UiBuilder) =
    let terminal = nui.backendType == UiBackendType.Terminal
    let popupWidth = if terminal: 48.0'f32 else: 320.0'f32
    let padX = if terminal: 1.0'f32 else: 12.0'f32
    let trackWidth = popupWidth - 2 * padX
    let progressHeight = if terminal: 1.0'f32 else: 10.0'f32
    let lineThickness = if terminal: 1.0'f32 else: 4.0'f32
    let lineY = (progressHeight - lineThickness) / 2.0'f32
    var anchorId: UiNodeId
    var anchorHovered = false
    nui.node:
      nui.debugName("copilot-usage-anchor")
      discard nui.fit()
      anchorId = nui.currentNode.id
      anchorHovered = nui.wasHovered(includeChildren = true)
      if nui.smallIconButton("Copilot usage", smallIconSvg(gaugePath), "AI", active = state.popupOpen):
        state.popupOpen = not state.popupOpen
        if state.popupOpen and not state.loading and
            (not state.loaded or epochTime() - state.fetchedAt > refreshIntervalSeconds):
          state.loading = true
          asyncSpawn fetchCopilotUsage(state)

    if state.popupOpen:
      let anchorPos = nui.absoluteNodePosPrev(anchorId)
      var popupHovered = false
      nui.withParent(nui.overlays):
        nui.layoutVertical("copilot-usage-popup"):
          popupHovered = nui.wasHovered(includeChildren = true)
          discard nui.width(popupWidth).fitY().fillBackground().styleIndex(UiStyleIndexTooltip)
            .backendBorderWidth(1, 0).backendPaddingX(12, 1).backendPaddingY(10, 0)
            .backendGap(if terminal: 0.0'f32 else: 6.0'f32)
          for line in tooltipLines(state):
            case line.kind
            of tlSeparator:
              nui.node:
                nui.debugName("copilot-usage-separator")
                discard nui.fillX().height(1).fillBackground()
                  .backgroundColor(nui.themeStyle(UiStyleIndexTooltip)[].borderColor)
            of tlProgress:
              nui.node:
                nui.debugName("copilot-usage-progress")
                discard nui.size(trackWidth, progressHeight)
                nui.node:
                  nui.debugName("copilot-usage-progress-track")
                  discard nui.styleIndex(UiStyleIndexSliderTrack)
                  discard nui.position(0, lineY)
                  discard nui.size(trackWidth, lineThickness)
                  discard nui.cornerRadius(lineThickness / 2.0'f32)
                  discard nui.fillBackground()
                nui.node:
                  nui.debugName("copilot-usage-progress-fill")
                  discard nui.styleIndex(UiStyleIndexSliderFill)
                  discard nui.position(0, lineY)
                  discard nui.size(trackWidth * clamp(line.ratio, 0.0'f32, 1.0'f32), lineThickness)
                  discard nui.cornerRadius(lineThickness / 2.0'f32)
                  discard nui.fillBackground()
            of tlChart:
              if not terminal and line.values.len > 0:
                let chartHeight = 40.0'f32
                var values = line.values
                var scale = 0.0
                if state.chartCumulative:
                  var running = 0.0
                  for v in values.mitems:
                    running += v
                    v = running
                  scale = if state.included > 0: state.included else: values[^1]
                else:
                  for v in values:
                    scale = max(scale, v)
                let step = trackWidth / values.len.float32
                let barWidth = max(1.0'f32, step - 2.0'f32)
                nui.node:
                  nui.debugName("copilot-usage-chart")
                  discard nui.size(trackWidth, chartHeight)
                  if nui.wasClicked(includeChildren = true):
                    state.chartCumulative = not state.chartCumulative
                  for i, v in values:
                    let ratio = if scale > 0: clamp(v / scale, 0.0, 1.0) else: 0.0
                    let x = i.float32 * step
                    nui.pushId(i.uint64)
                    nui.node:
                      nui.debugName("copilot-usage-chart-bar")
                      discard nui.offsets(x, 0, x + barWidth, 0)
                      nui.animate:
                        discard nui.anchorsAnim(0, 1.0'f32 - ratio.float32, 0, 1.0'f32).finishAnchors()
                      discard nui.styleIndex(UiStyleIndexSliderFill)
                      discard nui.fillBackground()
                    nui.popId()
            of tlText, tlMuted:
              nui.node:
                let style = if line.kind == tlMuted: UiStyleIndexMutedText else: UiStyleIndexDefaultText
                discard nui.fit().textStyleIndex(int(style)).text(line.text)
          discard nui.offsets(anchorPos.x + 11.0'f32, anchorPos.y - 4.0'f32, 0, 0)
            .pivot(0.5, 1)
          discard nui.finishAnchors()

      if nui.frameCtx.input.mousePressed != {} and not anchorHovered and not popupHovered:
        state.popupOpen = false

  proc init_module_copilot_usage*() {.cdecl, exportc, dynlib.} =
    let state = CopilotUsageState()
    if getService(StatusLineService).getSome(statusLine):
      statusLine.addRendererNui "copilot-usage", proc(nui: var UiBuilder) {.gcsafe, raises: [].} =
        {.cast(gcsafe).}:
          try:
            renderCopilotUsage(state, nui)
          except Exception as e:
            log lvlError, &"Failed to render copilot usage: {e.msg}"
