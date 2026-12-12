[CmdletBinding(DefaultParameterSetName = 'Message')]
param(
    [ValidateRange(1, 65535)][int]$Port,
    [string]$Instance,
    [Parameter(Mandatory)][string]$Repository,
    [Parameter(Mandatory, ParameterSetName = 'Message')][AllowEmptyString()][string]$Message,
    [Parameter(Mandatory, ParameterSetName = 'File')][string]$MessageFile
)

$ErrorActionPreference = 'Stop'
$utf8 = [System.Text.UTF8Encoding]::new($false, $true)
if ($PSCmdlet.ParameterSetName -eq 'File') {
    $Message = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $MessageFile).Path, $utf8)
}
function Read-Exactly([System.IO.Stream]$Stream, [int]$Count) {
    $buffer = [byte[]]::new($Count)
    $offset = 0
    while ($offset -lt $Count) {
        $read = $Stream.Read($buffer, $offset, $Count - $offset)
        if ($read -eq 0) { throw 'Nev closed the connection before acknowledging the request' }
        $offset += $read
    }
    return ,$buffer
}

function Invoke-NevRequest([int]$ServerPort, [string]$Token, [string]$Command,
    [object[]]$Arguments, [int]$Timeout = 10000) {
    $request = @{
        version = 1
        token = $Token
        command = $Command
        args = @($Arguments)
    } | ConvertTo-Json -Compress -Depth 10
    $payload = $utf8.GetBytes($request)
    if ($payload.Length -gt 1048576) { throw 'Nev request exceeds the 1 MiB limit' }
    $header = [BitConverter]::GetBytes([uint32]$payload.Length)
    if ([BitConverter]::IsLittleEndian) { [Array]::Reverse($header) }
    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $connect = $client.ConnectAsync('127.0.0.1', $ServerPort)
        if (-not $connect.Wait($Timeout)) { throw 'Timed out connecting to Nev' }
        [void]$connect.GetAwaiter().GetResult()
        $stream = $client.GetStream()
        $stream.ReadTimeout = $Timeout
        $stream.WriteTimeout = $Timeout
        $stream.Write($header, 0, $header.Length)
        $stream.Write($payload, 0, $payload.Length)
        $replyHeader = Read-Exactly $stream 4
        if ([BitConverter]::IsLittleEndian) { [Array]::Reverse($replyHeader) }
        $length = [BitConverter]::ToUInt32($replyHeader, 0)
        if ($length -eq 0 -or $length -gt 1048576) { throw 'Invalid Nev response length' }
        $response = $utf8.GetString((Read-Exactly $stream ([int]$length))) | ConvertFrom-Json
        if ($response.version -ne 1 -or $response.ok -isnot [bool]) { throw 'Invalid Nev acknowledgement' }
        if (-not $response.ok) { throw "Nev rejected the request: $($response.error)" }
        return $response.result
    }
    finally {
        $client.Dispose()
    }
}

function Normalize-Repository([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'Repository root is required' }
    $full = [System.IO.Path]::GetFullPath($Path)
    $root = [System.IO.Path]::GetPathRoot($full)
    if ($full.Length -gt $root.Length) { $full = $full.TrimEnd([char[]]@('\', '/')) }
    return $full
}

$Repository = Normalize-Repository $Repository
$comparison = if ([System.Environment]::OSVersion.Platform -eq 'Win32NT') {
    [System.StringComparison]::OrdinalIgnoreCase
} else { [System.StringComparison]::Ordinal }

function Test-NevRepository($Info, [string]$Root) {
    foreach ($candidate in $Info.repositories) {
        if ($candidate -is [string] -and
            [string]::Equals((Normalize-Repository $candidate), $Root, $comparison)) {
            return $true
        }
    }
    return $false
}

$inheritedPort = 0
$hasInheritedPort = [int]::TryParse($env:NEV_COMMAND_PORT, [ref]$inheritedPort) -and
    $inheritedPort -ge 1 -and $inheritedPort -le 65535
$useInheritedToken = $env:NEV_COMMAND_TOKEN -and
    (-not $PSBoundParameters.ContainsKey('Port') -or ($hasInheritedPort -and $Port -eq $inheritedPort)) -and
    (-not $PSBoundParameters.ContainsKey('Instance') -or $Instance -eq $env:NEV_COMMAND_INSTANCE)
if ($useInheritedToken) {
    if (-not $hasInheritedPort -or $env:NEV_COMMAND_TOKEN -notmatch '^[a-f0-9]{64}$' -or
        $env:NEV_COMMAND_INSTANCE -notmatch '^[a-f0-9]{24}$') {
        throw 'Invalid inherited Nev command-server environment'
    }
    $info = Invoke-NevRequest $inheritedPort $env:NEV_COMMAND_TOKEN 'command-server.info' @() |
        ConvertFrom-Json
    if ($info.version -ne 1 -or $info.instance -ne $env:NEV_COMMAND_INSTANCE -or
        $info.port -ne $inheritedPort -or -not (Test-NevRepository $info $Repository)) {
        throw 'Inherited Nev instance does not match the requested repository'
    }
    $null = Invoke-NevRequest $inheritedPort $env:NEV_COMMAND_TOKEN 'gitui.set-commit-message' @($Repository, $Message)
    Write-Output 'Commit message updated in Nev (not committed).'
    return
}

$stateRoot = if ([System.Environment]::OSVersion.Platform -eq 'Win32NT') {
    $env:APPDATA
} elseif ($IsMacOS) {
    Join-Path $HOME 'Library/Application Support'
} elseif ($env:XDG_STATE_HOME) {
    $env:XDG_STATE_HOME
} else { Join-Path $HOME '.local/state' }
$registry = Join-Path (Join-Path $stateRoot 'Nev') 'command-servers'

if (-not $PSBoundParameters.ContainsKey('Port') -and -not $PSBoundParameters.ContainsKey('Instance')) {
    if ($env:NEV_COMMAND_INSTANCE) {
        $Instance = $env:NEV_COMMAND_INSTANCE
    } elseif ($env:NEV_COMMAND_PORT) {
        $inheritedPort = 0
        if (-not [int]::TryParse($env:NEV_COMMAND_PORT, [ref]$inheritedPort) -or
            $inheritedPort -lt 1 -or $inheritedPort -gt 65535) {
            throw 'NEV_COMMAND_PORT must be an integer in 1..65535'
        }
        $Port = $inheritedPort
    }
}
if (-not (Test-Path -LiteralPath $registry -PathType Container)) {
    throw "No Nev instance registry at '$registry'. Enable command-server.port and command-server.registry.enabled, then restart Nev."
}

$candidates = @(
    foreach ($file in Get-ChildItem -LiteralPath $registry -Filter '*.json' -File | Sort-Object Name) {
        try {
            if ($file.Length -gt 65536) { throw 'Registry entry exceeds 64 KiB' }
            $entry = [IO.File]::ReadAllText($file.FullName, $utf8) | ConvertFrom-Json
            if ($entry.version -ne 1 -or $entry.instance -isnot [string] -or
                $entry.instance -notmatch '^[a-f0-9]{24}$' -or
                $entry.token -isnot [string] -or $entry.token -notmatch '^[a-f0-9]{64}$' -or
                $entry.port -lt 1 -or $entry.port -gt 65535 -or $entry.pid -lt 1 -or
                $entry.repositories -isnot [array] -or
                $file.BaseName -ne $entry.instance) {
                throw 'Invalid registry entry'
            }
            if ($Instance -and $entry.instance -ne $Instance) { continue }
            if ($Port -and $entry.port -ne $Port) { continue }
            try {
                $process = [System.Diagnostics.Process]::GetProcessById([int]$entry.pid)
                if ($process.HasExited) { continue }
            }
            catch [System.ArgumentException] {
                continue
            }
            $registryMatch = $false
            foreach ($root in $entry.repositories) {
                if ($root -is [string] -and
                    [string]::Equals((Normalize-Repository $root), $Repository, $comparison)) {
                    $registryMatch = $true
                    break
                }
            }
            if (-not $registryMatch) { continue }
            $info = Invoke-NevRequest $entry.port $entry.token 'command-server.info' @() 1000 |
                ConvertFrom-Json
            if ($info.version -ne 1 -or $info.instance -ne $entry.instance -or
                $info.pid -ne $entry.pid -or $info.port -ne $entry.port) {
                throw 'Registry identity does not match the live server'
            }
            if (Test-NevRepository $info $Repository) {
                [pscustomobject]@{ Entry = $entry; Info = $info }
            }
        }
        catch {
            Write-Warning "Ignoring Nev registry entry '$($file.Name)': $($_.Exception.Message)"
        }
    }
)
if ($candidates.Count -eq 0) {
    throw "No verified Nev instance has repository '$Repository' open for the requested selection."
}
if ($candidates.Count -gt 1) {
    $choices = $candidates | ForEach-Object {
        "instance=$($_.Info.instance), port=$($_.Info.port), pid=$($_.Info.pid), workspace=$($_.Info.workspace), session=$($_.Info.session)"
    }
    throw ("Multiple Nev instances match. Specify -Instance or -Port:`n" + ($choices -join "`n"))
}
$selected = $candidates[0].Entry
$null = Invoke-NevRequest $selected.port $selected.token 'gitui.set-commit-message' @($Repository, $Message)
Write-Output 'Commit message updated in Nev (not committed).'
