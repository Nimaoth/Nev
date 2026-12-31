import std/[options]
import misc/custom_async

const currentSourcePath2 = currentSourcePath()
include module_base

# Custom build runners. A build with `"runner": "<name>"` in the `builds` setting is not started in a
# terminal but handed to the runner registered under that name. The builds view shows the output.

type
  BuildRunRequest* = object
    name*: string ## Name of the build.
    command*: string ## The `command` of the build with variables (e.g. `${file}`) expanded.
    file*: string ## VFS path of the current Nim file, empty if there is none.

  BuildRunControl* = ref object
    ## Shared between the builds view and the runner.
    output*: proc(text: string) {.gcsafe, raises: [].} ## Appends text to the output of the build.
    cancelled*: bool ## Set when the user stops the build. Runners should check it between steps.

  ## Resolves to the exit code, or none if the build could not be run.
  BuildRunner* = proc(request: BuildRunRequest, control: BuildRunControl): Future[Option[int]] {.gcsafe, raises: [].}

# DLL API
proc registerBuildRunner*(name: string, runner: BuildRunner) {.modrtl, gcsafe, raises: [].}
proc getBuildRunner*(name: string): Option[BuildRunner] {.modrtl, gcsafe, raises: [].}

when implModule:
  import std/tables

  var runners: Table[string, BuildRunner]

  proc registerBuildRunner*(name: string, runner: BuildRunner) =
    {.gcsafe.}:
      runners[name] = runner

  proc getBuildRunner*(name: string): Option[BuildRunner] =
    {.gcsafe.}:
      if name in runners:
        return runners[name].some
