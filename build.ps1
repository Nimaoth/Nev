$buildExitCode = 0
Push-Location $PSScriptRoot
try {
    & nim .\tools\nev_build.nims build @args
    $buildExitCode = $LASTEXITCODE
}
finally {
    Pop-Location
}
exit $buildExitCode
