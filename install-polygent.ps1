<#
.SYNOPSIS
    Installs or upgrades Polygent components as Windows Services.

.DESCRIPTION
    Downloads the selected components (Server, Session Worker, Deployment Worker) from the
    Polygent GitHub releases, verifies their SHA-256 digests, extracts each into its own folder,
    writes the machine's settings to appsettings.Production.json, and registers an auto-start Windows Service
    with restart-on-failure recovery.

    Running it again upgrades in place: the service is stopped, the files of the previous
    package are replaced (including appsettings.json, so new defaults arrive), and
    appsettings.Production.json, logs and crash.log are kept. Settings an older install kept in
    appsettings.json are moved to appsettings.Production.json. For verified supporting releases,
    a Server on SQLite then has its database compacted before it starts again (after a verified
    full backup); -SkipCompaction skips this.

    A Session or Deployment Worker runs from versions\<version> in its folder under a small launcher,
    which is its service. When the Server is upgraded, each worker downloads its package of the new
    version from the Server and switches to it, and falls back to the version it ran when the new one
    does not start; the first run of this script on an older worker moves it to this layout.

    A new Server can take over the data of a Polygent Solo on this machine: the script asks, and
    continues only after Solo is closed. The Server backs that data up before it changes anything.

    Missing prerequisites (.NET 10 Hosting Bundle, Git for Windows) are downloaded from their
    vendors, hash-verified, and installed. Services run as LocalSystem.

    Any parameter left out is prompted for interactively, with a suggested default.

.NOTES
    Maintainers: team/docs/install/SCRIPT.md in the Polygent repository describes publishing, the
    product contracts this script depends on, and the design decisions behind it.

.EXAMPLE
    irm https://github.com/roeibajayo/polygent-official/releases/latest/download/install-polygent.ps1 | iex

    Runs the published script without saving it first.

.EXAMPLE
    & ([scriptblock]::Create((irm https://github.com/roeibajayo/polygent-official/releases/latest/download/install-polygent.ps1))) -Components DeployWorker

    Runs the published script with parameters.

.EXAMPLE
    .\install-polygent.ps1

.EXAMPLE
    .\install-polygent.ps1 -Components Server -DataRoot D:\Polygent -PublicUrl https://polygent.example.com

.EXAMPLE
    .\install-polygent.ps1 -Components SessionWorker -ServerUrl https://polygent.example.com

.EXAMPLE
    .\install-polygent.ps1 -Components Server -SoloDataFolder "$env:APPDATA\Polygent"

    Installs the Server on the data of your Polygent Solo.
#>
[CmdletBinding()]
param(
    # Components to install, upgrade, or uninstall.
    [string[]] $Components,

    # What to do with selected components that are already installed. Default: ask.
    # Components that are not installed are always installed (or skipped for Uninstall).
    [string] $Action,

    # Uninstall: also delete each component's StoragePath (database, working copies, logs).
    # Default: ask, with No as the default answer.
    [switch] $RemoveData,

    # Parent folder for program files; each component goes to its own subfolder.
    # Default: C:\Program Files\Polygent.
    [string] $InstallRoot,

    # Parent folder for component data; each component's StoragePath is a subfolder.
    # Default: the local drive with the most free space (<drive>:\Polygent, or C:\ProgramData\Polygent).
    [string] $DataRoot,

    # New Server: the data folder of the Polygent Solo to upgrade to Team (Solo's StoragePath, by default
    # %APPDATA%\Polygent). It becomes the Server's StoragePath. Default: ask; a run that asks nothing starts empty.
    [string] $SoloDataFolder,

    # Release to install, e.g. 1.1.0. Default: for workers, the release of the server they connect
    # to; otherwise the latest release.
    [string] $Version = 'latest',

    # Server: public HTTPS URL users browse to (sets ClientUrl and Login:ClientUrl).
    [string] $PublicUrl,

    # Workers: public URL of the Polygent server the worker connects to.
    [string] $ServerUrl,

    # Session Worker host API key (Hosts -> API Keys -> New API Key -> Session Worker).
    # SecureString or plain text; omit it to be prompted.
    $SessionWorkerApiKey,

    # Session Worker: WorkerConnects (the worker connects to the server with a host API key) or
    # ServerConnects (the server connects to this worker on -SessionWorkerListenPort; the worker never
    # connects to the server, and pairs with a one-time code instead of a key). Default: ask.
    [string] $SessionWorkerConnectionMode,

    # Session Worker in ServerConnects mode: the HTTPS port the server connects to. Default: 443.
    [int] $SessionWorkerListenPort = 443,

    # Session Worker in ServerConnects mode: the host name the server connects to, such as
    # worker.example.com. Set, the worker shares the port with IIS sites of other host names (HTTP.sys).
    # Default: none (the worker takes the whole port).
    [string] $SessionWorkerListenHostname,

    # Session Worker in ServerConnects mode: listen on 127.0.0.1 only, so no other machine reaches the port, for a
    # worker a Polygent server on the same machine relays (WorkerRelay). No inbound firewall rule is added.
    # Cannot be combined with -SessionWorkerListenHostname. Pass -SessionWorkerListenLocalOnly:$false to turn it off.
    [switch] $SessionWorkerListenLocalOnly,

    # Session Worker in ServerConnects mode: SelfSigned (the worker's own certificate, trusted by the
    # pairing code) or MachineStore (a CA certificate for -SessionWorkerListenHostname in
    # Cert:\LocalMachine\My, trusted by its issuer; renewals need no new pairing). Default: SelfSigned.
    [string] $SessionWorkerListenCertificate,

    # Deployment Worker host API key (Hosts -> API Keys -> New API Key -> Deploy Worker).
    # SecureString or plain text; omit it to be prompted.
    $DeployWorkerApiKey,

    # Workers: name shown on the Hosts page; also the Deployment Worker's stable ServerId.
    # Default: the computer name.
    [string] $WorkerName,

    # Register and configure the services without starting them.
    [switch] $NoStart,

    # Fail instead of installing missing prerequisites (.NET 10 Hosting Bundle, Git).
    [switch] $SkipPrerequisites,

    # Server upgrades: do not compact the SQLite database while the service is stopped.
    [switch] $SkipCompaction,

    # GitHub repository that publishes the release assets.
    [string] $Repository = 'roeibajayo/polygent-official',

    # Set by the script itself when it continues in an elevated window, which can run under another account:
    # the security identifier of the person who started it, whose Solo data it looks for.
    [string] $SoloUserSid
)

# Rebuilds this invocation as an encoded command that runs $ScriptPath with the same arguments.
# Secrets cross the process boundary DPAPI-encrypted for the current user; a process running as a
# different account cannot decrypt them and prompts again.
function Get-RelaunchCommand([string] $ScriptPath, $BoundParameters, [switch] $PassExitCode) {
    $quote = { param($value) "'" + ([string] $value).Replace("'", "''") + "'" }
    $decrypt = { param($secure) "`$(try { ConvertTo-SecureString $(& $quote (ConvertFrom-SecureString $secure)) } catch { `$null })" }
    $arguments = foreach ($entry in $BoundParameters.GetEnumerator()) {
        $value = $entry.Value
        if ($entry.Key -like '*ApiKey' -and $value -is [string] -and $value) { $value = ConvertTo-SecureString $value -AsPlainText -Force }
        if ($value -is [securestring]) { "-$($entry.Key) $(& $decrypt $value)"; continue }
        if ($value -is [switch]) { "-$($entry.Key):`$$($value.IsPresent.ToString().ToLowerInvariant())"; continue }
        if ($value -is [array]) { "-$($entry.Key) $(($value | ForEach-Object { & $quote $_ }) -join ',')"; continue }
        "-$($entry.Key) $(& $quote $value)"
    }
    $command = "& $(& $quote $ScriptPath) $($arguments -join ' ')"
    if ($PassExitCode) { $command += '; exit $LASTEXITCODE' }
    # A new process started through UAC does not inherit this session's environment.
    if ($env:GITHUB_TOKEN) {
        $token = & $decrypt (ConvertTo-SecureString $env:GITHUB_TOKEN -AsPlainText -Force)
        $command = "`$secureToken = $token; if (`$secureToken) { `$env:GITHUB_TOKEN = [pscredential]::new('token', `$secureToken).GetNetworkCredential().Password }; $command"
    }
    return [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
}

# Run as text ("irm <url> | iex", or "& ([scriptblock]::Create((irm <url>))) -Param ...") there is no
# file to relaunch elevated, 'exit' would close the caller's PowerShell window, and under iex every
# assignment below would land in the caller's session. So before anything else, save a copy to a
# temporary file and run it in a child process in this console. Under iex the script cannot read its
# own text and downloads the published copy. (Marker: polygent-installer-bootstrap.)
if (-not $PSCommandPath) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $installerText = "$($MyInvocation.MyCommand.ScriptBlock)"
    if ($installerText -notmatch 'polygent-installer-bootstrap') {
        $installerText = Invoke-RestMethod -UseBasicParsing -Headers @{ 'User-Agent' = 'polygent-installer' } `
            -Uri 'https://github.com/roeibajayo/polygent-official/releases/latest/download/install-polygent.ps1'
    }
    $installerCopy = Join-Path ([IO.Path]::GetTempPath()) 'install-polygent.ps1'
    [IO.File]::WriteAllText($installerCopy, $installerText, (New-Object Text.UTF8Encoding $true))
    & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -EncodedCommand (Get-RelaunchCommand $installerCopy $PSBoundParameters -PassExitCode)
    return
}

$ErrorActionPreference = 'Stop'

# Validated here rather than with [ValidateSet]: that attribute breaks "irm <url> | iex".
foreach ($name in @($Components)) {
    if ($name -and $name -notin 'Server', 'SessionWorker', 'DeployWorker') { throw "-Components accepts Server, SessionWorker, DeployWorker; got '$name'." }
}
if ($Action -and $Action -notin 'Upgrade', 'Uninstall') { throw "-Action accepts Upgrade or Uninstall; got '$Action'." }
if ($SessionWorkerConnectionMode -and $SessionWorkerConnectionMode -notin 'WorkerConnects', 'ServerConnects') {
    throw "-SessionWorkerConnectionMode accepts WorkerConnects or ServerConnects; got '$SessionWorkerConnectionMode'."
}
if ($SessionWorkerListenPort -lt 1 -or $SessionWorkerListenPort -gt 65535) { throw "-SessionWorkerListenPort must be a TCP port; got $SessionWorkerListenPort." }
if ($SessionWorkerListenHostname -and [Uri]::CheckHostName($SessionWorkerListenHostname) -ne 'Dns') {
    throw "-SessionWorkerListenHostname must be a DNS host name such as worker.example.com; got '$SessionWorkerListenHostname'."
}
if ($SessionWorkerListenLocalOnly -and $SessionWorkerListenHostname) {
    throw '-SessionWorkerListenLocalOnly cannot be combined with -SessionWorkerListenHostname: the worker listens either on this machine only, for a relay, or for a host name through HTTP.sys.'
}
if ($SessionWorkerListenCertificate -and $SessionWorkerListenCertificate -notin 'SelfSigned', 'MachineStore') {
    throw "-SessionWorkerListenCertificate accepts SelfSigned or MachineStore; got '$SessionWorkerListenCertificate'."
}
if ($SessionWorkerListenCertificate -eq 'MachineStore' -and -not $SessionWorkerListenHostname) {
    throw '-SessionWorkerListenCertificate MachineStore needs -SessionWorkerListenHostname: the host name the certificate is issued for.'
}
if ($SoloUserSid -and $SoloUserSid -notmatch '^S-1-[0-9-]+$') { throw "-SoloUserSid is set by the script itself; got '$SoloUserSid'." }
# The worker marks its HTTP.sys certificate bindings with this application ID (HttpSysCertificateBinding).
$script:SessionWorkerHttpSysAppId = '{5b0f7c1e-3d2a-4f6b-9e8c-7a1d2c3b4e5f}'
$ProgressPreference = 'SilentlyContinue'

$definitions = [ordered]@{
    Server        = @{ Label = 'Server'; Summary = 'Web app and API; runs sessions itself or on Session Workers'; Asset = 'server'; Folder = 'server'; Exe = 'Polygent.Api.exe'; ServiceName = 'Polygent'; DisplayName = 'Polygent Server' }
    SessionWorker = @{ Label = 'Session Worker'; Summary = 'Runs agent sessions on this machine for a Server'; Asset = 'session-worker'; Folder = 'session-worker'; Exe = 'Polygent.SessionWorker.exe'; ServiceName = 'PolygentSessionWorker'; DisplayName = 'Polygent Session Worker' }
    DeployWorker  = @{ Label = 'Deployment Worker'; Summary = 'Runs preview deployment slots on this machine'; Asset = 'deploy-worker'; Folder = 'deploy-worker'; Exe = 'Polygent.DeployWorker.exe'; ServiceName = 'PolygentDeploymentWorker'; DisplayName = 'Polygent Deployment Worker' }
}

# Files that belong to the operator, not the package: never deleted or overwritten on upgrade.
$productionSettingsName = 'appsettings.Production.json'
$baselineName = 'install-baseline.json'  # copy of the installed package's appsettings.json
$preservedNames = @($productionSettingsName, $baselineName, 'crash.log')
$preservedDirs = @('logs')
$manifestName = 'install-manifest.txt'
# A worker package that carries launcher\ runs from versions\<version> under Polygent.WorkerLauncher, which is
# its service. The launcher owns updates\state.json (the version it starts); the worker writes its switch files
# next to it. The state lives in updates\ because a custom service account may modify only versions\ and updates\.
$launcherExe = 'Polygent.WorkerLauncher.exe'
$launcherStateName = 'updates\state.json'
# The release manifest public key: base64 P-256 SubjectPublicKeyInfo (team/scripts/New-ReleaseSigningKey.ps1). Set it
# before publishing a signed release; it must equal the POLYGENT_RELEASE_PUBLIC_KEY repository variable. It is
# Polygent's own key, not the Authenticode certificate, so a certificate renewal never needs a new installer.
$releasePublicKey = 'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAESwEWL9dS3GyHXR0YfxCae0Uwm9R8t/+nQ8W/7io/30HT3x4K7Jjveq9oFS5BUky9TjzaUUqgXWvM7DDVDwnqJg=='

#region Helpers

# Verifies an extracted package against its signed release-manifest.json before anything is stopped or replaced:
# the same check each executable makes at startup (team/src/release-integrity/ReleaseIntegrity.cs).
function Assert-ReleaseIntegrity([string] $Directory, [string] $Component, [string] $Version, [string] $PublicKey = $releasePublicKey) {
    $root = [IO.Path]::GetFullPath($Directory).TrimEnd('\', '/')
    $manifestPath = Join-Path $root 'release-manifest.json'
    $signaturePath = Join-Path $root 'release-manifest.signature.json'
    # Explicit compatibility boundary: the historical 1.7.8 and earlier releases predate signed packages.
    if (-not (Test-Path -LiteralPath $manifestPath) -and [version](($Version -replace '^v', '') -split '-')[0] -le [version]'1.7.8') { return }
    # A P-256 SubjectPublicKeyInfo is a fixed 27-byte header followed by the point's X and Y. Windows PowerShell's
    # .NET Framework cannot import SubjectPublicKeyInfo, so the point is read from it directly.
    if ($PublicKey -cnotmatch '^MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE[A-Za-z0-9+/]{86}==$') { throw 'This installer has no pinned release public key. Download the current installer and run it again.' }
    if (-not (Test-Path -LiteralPath $manifestPath) -or -not (Test-Path -LiteralPath $signaturePath)) { throw "Release integrity check failed: the $Component package has no signed release manifest." }
    if ((Get-Item -LiteralPath $manifestPath).Length -gt 4194304 -or (Get-Item -LiteralPath $signaturePath).Length -gt 65536) { throw 'Release integrity check failed: the release manifest is oversized.' }
    $bytes = [IO.File]::ReadAllBytes($manifestPath)
    $signature = [IO.File]::ReadAllText($signaturePath) | ConvertFrom-Json
    $signatureBytes = [Convert]::FromBase64String([string]$signature.signature)
    $spki = [Convert]::FromBase64String($PublicKey)
    $point = New-Object Security.Cryptography.ECPoint
    $point.X = [byte[]]$spki[27..58]
    $point.Y = [byte[]]$spki[59..90]
    $parameters = New-Object Security.Cryptography.ECParameters
    $parameters.Curve = [Security.Cryptography.ECCurve+NamedCurves]::nistP256
    $parameters.Q = $point
    $key = [Security.Cryptography.ECDsa]::Create($parameters)
    try {
        if ($signature.algorithm -cne 'ES256' -or $signatureBytes.Length -ne 64 -or -not $key.VerifyData($bytes, $signatureBytes, [Security.Cryptography.HashAlgorithmName]::SHA256)) {
            throw "Release integrity check failed: the $Component package is not signed by the Polygent release key."
        }
    } finally { $key.Dispose() }
    $manifest = [Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json
    if ($manifest.testSigning) { throw "Release integrity check failed: the $Component package is test-signed." }
    if ($manifest.schema -ne 1 -or $manifest.component -cne $Component -or $manifest.version -cne $Version) {
        throw "Release integrity check failed: the package is signed as $($manifest.component) $($manifest.version), not $Component $Version."
    }
    $seen = @{}
    $directories = @{$root = $true}
    foreach ($file in $manifest.files) {
        $relative = [string]$file.path
        if (-not $relative -or $relative.Contains('\') -or $relative.Contains(':') -or @($relative.Split('/') | Where-Object { $_ -in @('', '.', '..') }).Count -gt 0 -or $seen.ContainsKey($relative)) { throw "Release integrity check failed: the manifest lists an invalid or duplicate path '$relative'." }
        $seen[$relative] = $true
        $path = [IO.Path]::GetFullPath((Join-Path $root $relative))
        if (-not $path.StartsWith($root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { throw "Release integrity check failed: the manifest path '$relative' escapes the package." }
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Release integrity check failed for ${relative}: the file is missing." }
        for ($current = $path; $current.Length -gt $root.Length; $current = [IO.Path]::GetDirectoryName($current)) {
            if (([IO.File]::GetAttributes($current) -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw "Release integrity check failed for ${relative}: linked files are not allowed." }
        }
        if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $file.sha256) { throw "Release integrity check failed for ${relative}: the file differs from the signed release." }
        $directories[[IO.Path]::GetDirectoryName($path)] = $true
    }
    if ($seen.Count -eq 0) { throw 'Release integrity check failed: the manifest lists no files.' }
    foreach ($folder in $directories.Keys) {
        foreach ($file in Get-ChildItem -LiteralPath $folder -File) {
            if ($file.Name -match '(?i)(\.dll|\.exe|\.deps\.json|\.runtimeconfig\.json)$') {
                $relative = $file.FullName.Substring($root.Length + 1).Replace('\', '/')
                if (-not $seen.ContainsKey($relative)) { throw "Release integrity check failed for ${relative}: the file is not part of the signed release." }
            }
        }
    }
}

function Write-Step([string] $Message) { Write-Host "==> $Message" -ForegroundColor Cyan }
function Write-Note([string] $Message) { Write-Host "    $Message" }

$script:Prompted = $false

function Read-Value([string] $Prompt, [string] $Default, [switch] $Required) {
    $script:Prompted = $true
    while ($true) {
        $suffix = if ($Default) { " [$Default]" } else { '' }
        $value = Read-Host "$Prompt$suffix"
        if ([string]::IsNullOrWhiteSpace($value)) { $value = $Default }
        if ($value -or -not $Required) { return $value }
        Write-Host '    A value is required.' -ForegroundColor Yellow
    }
}

function Read-YesNo([string] $Prompt, [bool] $Default = $true) {
    $script:Prompted = $true
    $hint = if ($Default) { '[Y/n]' } else { '[y/N]' }
    while ($true) {
        $answer = Read-Host "$Prompt $hint"
        if ([string]::IsNullOrWhiteSpace($answer)) { return $Default }
        if ($answer -match '^(y|yes)$') { return $true }
        if ($answer -match '^(n|no)$') { return $false }
    }
}

function Read-Choice([string] $Prompt, [string[]] $Options) {
    for ($i = 0; $i -lt $Options.Count; $i++) { Write-Host "  $($i + 1)) $($Options[$i])" }
    while ($true) {
        $answer = Read-Value $Prompt '1'
        $n = 0
        if ([int]::TryParse($answer, [ref] $n) -and $n -ge 1 -and $n -le $Options.Count) { return $Options[$n - 1] }
        Write-Host '    Invalid selection.' -ForegroundColor Yellow
    }
}

function Read-Secret([string] $Prompt) {
    $script:Prompted = $true
    while ($true) {
        $value = Read-Host $Prompt -AsSecureString
        if ($value.Length -gt 0) { return $value }
        Write-Host '    A value is required.' -ForegroundColor Yellow
    }
}

# API key parameters accept a SecureString (when the script is invoked in-process) or plain text
# (the only form that survives "powershell -File", which passes arguments as strings).
function ConvertTo-SecretValue($Value, [string] $Name) {
    if ($null -eq $Value -or $Value -is [securestring]) { return $Value }
    $text = [string] $Value
    if ($text -eq 'System.Security.SecureString') {
        throw "-$Name received a SecureString through 'powershell -File', which turns it into text. Omit -$Name to be prompted for the key, or pass the key as plain text."
    }
    if (-not $text) { return $null }
    return ConvertTo-SecureString $text -AsPlainText -Force
}

function ConvertTo-PlainText([securestring] $Value) {
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Value)
    try { [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

function Assert-AbsoluteUrl([string] $Url, [string] $Name) {
    $uri = $null
    if (-not [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref] $uri) -or $uri.Scheme -notin 'http', 'https') {
        throw "$Name must be an absolute http(s) URL, got '$Url'."
    }
    if ($uri.Scheme -eq 'http' -and -not $uri.IsLoopback) {
        Write-Warning "$Name uses plain HTTP. Production traffic must go through HTTPS."
    }
    return $Url.TrimEnd('/')
}

function Get-JsonValue($Object, [string] $Path) {
    $node = $Object
    foreach ($part in $Path -split ':') {
        if ($null -eq $node -or -not ($node.PSObject.Properties.Name -contains $part)) { return $null }
        $node = $node.$part
    }
    return $node
}

function Set-JsonValue($Object, [string] $Path, $Value) {
    $parts = $Path -split ':'
    $node = $Object
    for ($i = 0; $i -lt $parts.Length - 1; $i++) {
        $name = $parts[$i]
        if (-not ($node.PSObject.Properties.Name -contains $name) -or $null -eq $node.$name) {
            $node | Add-Member -NotePropertyName $name -NotePropertyValue ([pscustomobject]@{}) -Force
        }
        $node = $node.$name
    }
    $node | Add-Member -NotePropertyName $parts[-1] -NotePropertyValue $Value -Force
}

# The services load appsettings through .NET configuration, which accepts comments and trailing
# commas, so hand-edited files often contain them. Windows PowerShell's ConvertFrom-Json rejects both
# ("Invalid JSON primitive: ."), so they are removed outside strings first.
function ConvertFrom-JsonText([string] $Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $out = New-Object Text.StringBuilder $Text.Length
    $inString = $false
    $i = 0
    while ($i -lt $Text.Length) {
        $c = $Text[$i]
        $next = if ($i + 1 -lt $Text.Length) { $Text[$i + 1] } else { [char] 0 }
        if ($inString) {
            [void] $out.Append($c)
            if ($c -eq [char] '\') { [void] $out.Append($next); $i += 2; continue }
            if ($c -eq [char] '"') { $inString = $false }
            $i++
            continue
        }
        if ($c -eq [char] '/' -and $next -eq [char] '/') {
            $end = $Text.IndexOf("`n", $i)
            $i = if ($end -lt 0) { $Text.Length } else { $end }
            continue
        }
        if ($c -eq [char] '/' -and $next -eq [char] '*') {
            $end = $Text.IndexOf('*/', $i + 2)
            $i = if ($end -lt 0) { $Text.Length } else { $end + 2 }
            continue
        }
        if ($c -eq [char] '}' -or $c -eq [char] ']') {
            $j = $out.Length - 1
            while ($j -ge 0 -and [char]::IsWhiteSpace($out[$j])) { $j-- }
            if ($j -ge 0 -and $out[$j] -eq [char] ',') { [void] $out.Remove($j, 1) }
        }
        if ($c -eq [char] '"') { $inString = $true }
        [void] $out.Append($c)
        $i++
    }
    return $out.ToString() | ConvertFrom-Json
}

function Read-JsonFile([string] $Path) {
    if (-not (Test-Path $Path)) { return $null }
    try { return ConvertFrom-JsonText (Get-Content -Raw -Path $Path) }
    catch { throw "Could not parse '$Path' as JSON: $($_.Exception.Message)" }
}

function Write-JsonFile([string] $Path, $Value) {
    [IO.File]::WriteAllText($Path, ($Value | ConvertTo-Json -Depth 32), (New-Object Text.UTF8Encoding $false))
}

function Test-JsonObject($Value) { return $Value -is [Management.Automation.PSCustomObject] }

# Copies $Source into $Target. Without -Override, values already in $Target win.
function Merge-Json($Target, $Source, [switch] $Override) {
    foreach ($property in $Source.PSObject.Properties) {
        $name = $property.Name
        $exists = $Target.PSObject.Properties.Name -contains $name
        if ($exists -and (Test-JsonObject $Target.$name) -and (Test-JsonObject $property.Value)) {
            Merge-Json $Target.$name $property.Value -Override:$Override
        }
        elseif (-not $exists -or $Override) {
            $Target | Add-Member -NotePropertyName $name -NotePropertyValue $property.Value -Force
        }
    }
}

# The values in $Current that differ from (or are absent in) $Baseline, keeping the nesting.
# Arrays are compared and copied whole.
function Get-JsonOverrides($Current, $Baseline) {
    $overrides = [pscustomobject]@{}
    foreach ($property in $Current.PSObject.Properties) {
        $name = $property.Name
        $inBaseline = $Baseline -and ($Baseline.PSObject.Properties.Name -contains $name)
        $baseValue = if ($inBaseline) { $Baseline.$name } else { $null }
        if ($inBaseline -and (Test-JsonObject $property.Value) -and (Test-JsonObject $baseValue)) {
            $nested = Get-JsonOverrides $property.Value $baseValue
            if (@($nested.PSObject.Properties).Count -gt 0) { $overrides | Add-Member -NotePropertyName $name -NotePropertyValue $nested }
        }
        elseif (-not $inBaseline -or (ConvertTo-Json -InputObject $property.Value -Compress -Depth 32) -ne (ConvertTo-Json -InputObject $baseValue -Compress -Depth 32)) {
            $overrides | Add-Member -NotePropertyName $name -NotePropertyValue $property.Value
        }
    }
    return $overrides
}

# appsettings.json belongs to the package and is replaced on every upgrade so new defaults arrive.
# Everything this script or the operator sets lives in appsettings.Production.json, which the
# services load on top of it (they run in the Production environment) and which upgrades keep.
# This returns appsettings.json overlaid by the selected environment's settings (Production by default).
function Read-AppSettings([string] $Directory, [string] $EnvironmentName = 'Production') {
    $settings = Read-JsonFile (Join-Path (Get-PackageDir $Directory) 'appsettings.json')
    if (-not $settings) { $settings = [pscustomobject]@{} }
    $overrides = Read-JsonFile (Join-Path $Directory "appsettings.$EnvironmentName.json")
    if ($overrides) { Merge-Json $settings $overrides -Override }
    return $settings
}

# The appsettings.json a given release shipped, used to tell operator edits from package defaults.
function Get-ReleaseAppSettings([string] $Version, $Definition, [string] $TempRoot) {
    if ($Version -eq $releaseVersion) { return Read-JsonFile (Join-Path $TempRoot "$($Definition.Asset)\appsettings.json") }
    try {
        $baselineRelease = Get-GitHubRelease $Repository "v$Version"
        $zip = Join-Path $TempRoot "baseline-$($Definition.Asset)-$Version.zip"
        Save-GitHubAsset $baselineRelease "$($Definition.Asset)-$Version-win-x64.zip" $zip
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $archive = [IO.Compression.ZipFile]::OpenRead($zip)
        try {
            $entry = $archive.GetEntry('appsettings.json')
            if (-not $entry) { return $null }
            $reader = New-Object IO.StreamReader($entry.Open())
            try { return ConvertFrom-JsonText $reader.ReadToEnd() } finally { $reader.Dispose() }
        }
        finally { $archive.Dispose() }
    }
    catch { return $null }
}

# Folders created directly under a drive root inherit "Authenticated Users: Modify", which would
# let any local user replace binaries that run as LocalSystem, or read the API keys in
# appsettings.Production.json. New (or still empty) folders get an explicit ACL instead of the inherited one;
# folders that already hold content keep the permissions the operator gave them.
function New-ProtectedDirectory([string] $Path, [switch] $AllowUsersRead) {
    if ([IO.Path]::GetPathRoot($Path).TrimEnd('\') -eq $Path.TrimEnd('\')) { return }  # never re-ACL a drive root
    if (Test-Path $Path) {
        if (Get-ChildItem -Path $Path -Force) { return }
    }
    else {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
    $grants = @('*S-1-5-32-544:(OI)(CI)F', '*S-1-5-18:(OI)(CI)F')  # Administrators, SYSTEM
    if ($AllowUsersRead) { $grants += '*S-1-5-32-545:(OI)(CI)RX' }  # Users
    & icacls.exe $Path /inheritance:r /grant:r @grants | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls failed to set permissions on '$Path' (exit code $LASTEXITCODE)." }
}

function Get-InstalledService([string] $Name) {
    return Get-CimInstance -ClassName Win32_Service -Filter "Name='$Name'"
}

# The folder a component's package runs from: versions\<current> of a worker under the launcher, else the
# install folder itself.
function Get-PackageDir([string] $InstallDir) {
    $state = try { Read-JsonFile (Join-Path $InstallDir $launcherStateName) } catch { $null }
    if ($state -and "$($state.current)") { return Join-Path $InstallDir "versions\$($state.current)" }
    return $InstallDir
}

# Every process started from a file under the folder: a worker's launcher and the worker it runs.
function Get-ProcessesUnder([string] $Directory) {
    $prefix = [IO.Path]::GetFullPath($Directory).TrimEnd('\') + '\'
    return @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) })
}

# The worker's own arguments in a service command line: everything after the executable, or after the
# launcher's "--" separator when the service runs the launcher.
function Get-ServiceWorkerArguments([string] $PathName) {
    $pathName = $PathName.Trim()
    if ($pathName.StartsWith('"')) { $exe = $pathName.Substring(1, $pathName.IndexOf('"', 1) - 1); $rest = $pathName.Substring($pathName.IndexOf('"', 1) + 1) }
    else { $exe = ($pathName -split ' ')[0]; $rest = $pathName.Substring($exe.Length) }
    $rest = $rest.Trim()
    if ((Split-Path -Leaf $exe) -ne $launcherExe) { return $rest }
    if ($rest -match '(?:^|\s)--(?:\s+(?<args>.*))?$') { return "$($Matches['args'])".Trim() }
    return ''
}

# Points an existing service at the executable this run installed, keeping arguments an operator gave the
# worker (behind the launcher's "--" separator when the service runs the launcher). A service already running
# that executable keeps its command line.
function Set-ServiceCommandLine([string] $Name, [string] $CommandLine, [string] $ExePath) {
    $service = Get-InstalledService $Name
    if ((Get-ServiceExePath $service) -eq $ExePath) { return }
    $workerArguments = Get-ServiceWorkerArguments $service.PathName
    if ($workerArguments) {
        $separator = if ((Split-Path -Leaf $ExePath) -eq $launcherExe) { ' -- ' } else { ' ' }
        $CommandLine = "$CommandLine$separator$workerArguments"
    }
    $result = Invoke-CimMethod -InputObject $service -MethodName Change -Arguments @{ PathName = $CommandLine }
    if ($result.ReturnValue -ne 0) { throw "Could not change the command line of service '$Name' (Win32_Service.Change returned $($result.ReturnValue))." }
    Write-Note "Service '$Name' now runs $CommandLine."
}

function Get-ServiceExePath($Service) {
    $pathName = $Service.PathName.Trim()
    if ($pathName.StartsWith('"')) { return $pathName.Substring(1, $pathName.IndexOf('"', 1) - 1) }
    return ($pathName -split ' ')[0]
}

# Seconds a component may spend finishing running work before it stops. Only the Session Worker
# drains (running sessions and hook tasks); its host allows 30s on top for the rest of shutdown.
function Get-StopDrainSeconds($Item) {
    if ($Item.Key -ne 'SessionWorker') { return 0 }
    $value = Get-JsonValue (Read-AppSettings $Item.InstallDir) 'ShutdownDrainTimeoutSeconds'
    if ($null -eq $value) { return 600 }
    return [math]::Max(0, [int] $value)
}

function Test-StopKeyPressed {
    try {
        while ([Console]::KeyAvailable) {
            if ([Console]::ReadKey($true).Key -eq [ConsoleKey]::S) { return $true }
        }
    }
    catch { }  # no interactive console (redirected input)
    return $false
}

# The stop is requested without blocking so the wait can be reported, and skipped with S while a
# Session Worker drains. A service still running after its drain time plus a grace period has its
# processes (every process started from its install folder) ended, so an upgrade never waits forever.
function Stop-ComponentService([string] $Name, [string] $InstallDir, [int] $DrainSeconds = 0) {
    $service = Get-Service -Name $Name
    if ($service.Status -ne 'Stopped') {
        Write-Note "Stopping service '$Name'..."
        if ($service.Status -ne 'StopPending') { $service.Stop() }
        $budget = $DrainSeconds + 120
        if ($DrainSeconds -gt 0) {
            Write-Note "Running sessions get up to $([math]::Ceiling($DrainSeconds / 60)) min to finish (ShutdownDrainTimeoutSeconds). Press S to stop now and abandon them."
        }
        $started = Get-Date
        $nextReport = 30
        while ($true) {
            $service.Refresh()
            if ($service.Status -eq 'Stopped') { break }
            $elapsed = [int] ((Get-Date) - $started).TotalSeconds
            $skipped = $DrainSeconds -gt 0 -and (Test-StopKeyPressed)
            if ($skipped -or $elapsed -ge $budget) {
                $reason = if ($skipped) { 'Stop requested' } else { "Service '$Name' did not stop within $elapsed s" }
                Write-Warning "$reason; ending its process. Work it was still running is abandoned."
                Get-ProcessesUnder $InstallDir | Stop-Process -Force -ErrorAction SilentlyContinue
                break
            }
            if ($elapsed -ge $nextReport) {
                Write-Note "Still stopping ($elapsed s of up to $budget s)..."
                $nextReport += 30
            }
            Start-Sleep -Milliseconds 500
        }
    }
    # The processes can outlive the SCM "stopped" state briefly and keep their files locked.
    $deadline = (Get-Date).AddSeconds(60)
    while ((Get-ProcessesUnder $InstallDir).Count -gt 0 -and (Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 500
    }
}

# Set only after verifying --sqlite-compact in a published server package; older binaries start the server.
[version] $minimumCompactionVersion = $null

# Compacts the Server's SQLite database while the service is stopped for an upgrade: with the new
# release's binaries, before they migrate it, so the verified full backup it writes first is also a
# pre-upgrade backup. It runs with the service's environment on top of this process's. Returns $null
# when skipped, else the exit code (0 compacted or nothing to reclaim; 1 refused or failed with the
# database intact; 2 the database could not be verified and must be restored before starting) and the
# backup it wrote.
function Invoke-DatabaseCompaction($Item, [string] $TargetVersion) {
    if ($null -eq $minimumCompactionVersion) {
        Write-Note 'Database compaction has no verified supporting release yet; skipped.'
        return $null
    }
    if ([version](($TargetVersion.TrimStart('v') -split '-')[0]) -lt $minimumCompactionVersion) {
        Write-Note "Database compaction needs release $minimumCompactionVersion or later; skipped."
        return $null
    }

    $serviceSettings = Get-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Services\$($Item.Definition.ServiceName)" -ErrorAction SilentlyContinue
    $serviceEnvironment = @(foreach ($entry in @($serviceSettings.Environment)) {
        if ("$entry" -match '^([^=]+)=(.*)$') { [pscustomobject]@{ Name = $Matches[1]; Value = $Matches[2] } }
    })

    $environment = @{}
    foreach ($variable in $serviceEnvironment) { $environment[$variable.Name] = $variable.Value }
    foreach ($name in 'DOTNET_ENVIRONMENT', 'ASPNETCORE_ENVIRONMENT') {
        if (-not $environment.ContainsKey($name)) { $environment[$name] = [Environment]::GetEnvironmentVariable($name, 'Machine') }
    }
    $environmentName = if ($environment.DOTNET_ENVIRONMENT) { $environment.DOTNET_ENVIRONMENT } elseif ($environment.ASPNETCORE_ENVIRONMENT) { $environment.ASPNETCORE_ENVIRONMENT } else { 'Production' }
    $settings = Read-AppSettings $Item.InstallDir $environmentName
    $configurationKeys = @{ StoragePath = 'StoragePath'; Database__Provider = 'Database:Provider'; Database__ConnectionString = 'Database:ConnectionString' }
    foreach ($name in $configurationKeys.Keys) {
        if ($environment.ContainsKey($name)) { continue }
        $value = Get-JsonValue $settings $configurationKeys[$name]
        $machineValue = [Environment]::GetEnvironmentVariable($name, 'Machine')
        if ($null -ne $machineValue) { $value = $machineValue }
        $environment[$name] = $value
    }
    $provider = $environment.Database__Provider
    if ("$provider" -notin 'Sqlite', '1') {
        Write-Note "Database provider is '$provider'; SQLite compaction skipped."
        return $null
    }
    if ([string]::IsNullOrWhiteSpace($environment.StoragePath) -and [string]::IsNullOrEmpty($environment.Database__ConnectionString)) {
        Write-Warning "Database compaction was not run: the service has no explicit StoragePath or Database:ConnectionString, and its default depends on its account, not the administrator running this script. Set either setting to the service's existing database location, then retry. No database was opened or created."
        return [pscustomobject]@{ ExitCode = 1; BackupPath = $null }
    }

    Write-Note 'Compacting the SQLite database (a verified full backup is written first)...'
    $saved = @{}
    foreach ($name in $environment.Keys) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        [Environment]::SetEnvironmentVariable($name, $environment[$name], 'Process')
    }
    $captured = @{ BackupPath = $null }
    # Refusals arrive on stderr; under 'Stop' Windows PowerShell would turn the first line into an exception.
    $ErrorActionPreference = 'Continue'
    try {
        & (Join-Path $Item.InstallDir $Item.Definition.Exe) --sqlite-compact --yes 2>&1 | ForEach-Object {
            $line = "$_"
            if ($line.StartsWith('Backup: ')) { $captured.BackupPath = $line.Substring('Backup: '.Length) }
            Write-Note "  $line"
        }
        $exitCode = $LASTEXITCODE
    }
    finally {
        foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name], 'Process') }
    }
    return [pscustomobject]@{ ExitCode = $exitCode; BackupPath = $captured.BackupPath }
}

function Get-ComponentState([string] $Key) {
    $service = Get-InstalledService $definitions[$Key].ServiceName
    if (-not $service) { return [pscustomobject]@{ Installed = $false; Service = $null; Status = 'Not installed'; Version = $null; InstallDir = $null } }
    # Under the launcher the service runs the launcher in the install folder; the version is the worker's.
    $installDir = Split-Path -Parent (Get-ServiceExePath $service)
    $exe = Join-Path (Get-PackageDir $installDir) $definitions[$Key].Exe
    $version = (Get-Item -Path $exe -ErrorAction SilentlyContinue).VersionInfo.ProductVersion
    $version = if ($version) { 'v' + ($version -split '\+')[0] } else { 'unknown version' }
    return [pscustomobject]@{ Installed = $true; Service = $service; Status = $service.State; Version = $version; InstallDir = $installDir }
}

# Only folders this script created or configured are ever deleted; this guards against a
# misconfigured StoragePath pointing at a drive root or a system folder.
function Test-SafeToDelete([string] $Path) {
    if (-not $Path) { return $false }
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    if ([IO.Path]::GetPathRoot($full).TrimEnd('\') -eq $full) { return $false }
    $protected = @($env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, $env:USERPROFILE, (Split-Path -Parent $env:USERPROFILE)) |
        Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') }
    return $full -notin $protected
}

function Remove-DirectoryTree([string] $Path) {
    if (-not (Test-Path $Path)) { return }
    try { Remove-Item -Path $Path -Recurse -Force }
    catch {
        # Working copies can exceed MAX_PATH, which Windows PowerShell's Remove-Item cannot delete.
        & cmd.exe /c "rd /s /q `"\\?\$([IO.Path]::GetFullPath($Path))`""
        if (Test-Path $Path) { throw "Could not delete '$Path': $($_.Exception.Message)" }
    }
}

# A folder cannot be renamed while a file in it is open, and on-access antivirus opens the executables
# robocopy has just written to scan them. So the rename is retried while that scan finishes. Not Move-Item:
# when the rename fails it has already created the destination folder, which then fails every retry.
function Move-DirectoryWithRetry([string] $Source, [string] $Destination, [int] $TimeoutSeconds = 60) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ($true) {
        try {
            [IO.Directory]::Move($Source, $Destination)
            return
        }
        catch {
            if ((Get-Date) -ge $deadline) {
                throw "Could not rename '$Source' to '$Destination' within $TimeoutSeconds s; another program (often antivirus) still has a file in it open: $($_.Exception.GetBaseException().Message)"
            }
            Start-Sleep -Milliseconds 500
        }
    }
}

function Remove-EmptyDirectory([string] $Path) {
    if ((Test-SafeToDelete $Path) -and (Test-Path $Path) -and -not (Get-ChildItem -Path $Path -Force)) {
        Remove-Item -Path $Path -Force
    }
}

# A Session Worker with a ListenHostname bound its certificate to that name in HTTP.sys; the binding
# outlives the service, so it is removed here, and only while it is still the worker's.
function Remove-SessionWorkerHttpSysBinding($Item) {
    $settingsPath = Join-Path $Item.InstallDir $productionSettingsName
    if (-not (Test-Path $settingsPath)) { return }
    $settings = Read-JsonFile $settingsPath
    $hostname = Get-JsonValue $settings 'ListenHostname'
    if (-not $hostname) { return }
    $port = Get-JsonValue $settings 'ListenPort'
    if (-not $port) { $port = 443 }

    $endpoint = "$($hostname):$port"
    $binding = & netsh.exe http show sslcert "hostnameport=$endpoint" 2>&1
    if ($LASTEXITCODE -ne 0 -or -not (($binding -join "`n") -match [regex]::Escape($script:SessionWorkerHttpSysAppId))) { return }
    & netsh.exe http delete sslcert "hostnameport=$endpoint" | Out-Null
    if ($LASTEXITCODE -eq 0) { Write-Note "Removed the HTTP.sys certificate binding of $endpoint." }
    else { Write-Warning "Could not remove the HTTP.sys certificate binding of $endpoint; run: netsh http delete sslcert hostnameport=$endpoint" }
}

function Uninstall-Component($Item) {
    $definition = $Item.Definition
    Stop-ComponentService $definition.ServiceName $Item.InstallDir (Get-StopDrainSeconds $Item)
    & sc.exe delete $definition.ServiceName | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not delete service '$($definition.ServiceName)' (sc.exe exit code $LASTEXITCODE)." }
    Write-Note "Removed service '$($definition.ServiceName)'."

    if ($Item.Key -eq 'SessionWorker') { Remove-SessionWorkerHttpSysBinding $Item }

    if ($Item.ScriptInstalled) {
        Remove-DirectoryTree $Item.InstallDir
        Write-Note "Removed $($Item.InstallDir)."
        Remove-EmptyDirectory (Split-Path -Parent $Item.InstallDir)
    }
    else {
        Write-Note "Kept $($Item.InstallDir): it was not installed by this script."
    }

    if ($Item.RemoveData) {
        Remove-DirectoryTree $Item.DataDir
        Write-Note "Removed $($Item.DataDir)."
        Remove-EmptyDirectory (Split-Path -Parent $Item.DataDir)
    }
}

function Get-RelativeFiles([string] $Root) {
    $prefix = $Root.TrimEnd('\').Length + 1
    return @(Get-ChildItem -Path $Root -Recurse -File | ForEach-Object { $_.FullName.Substring($prefix) })
}

function Test-Preserved([string] $RelativePath) {
    $first = ($RelativePath -split '\\')[0]
    return ($RelativePath -in $preservedNames) -or ($first -in $preservedDirs) -or ($RelativePath -eq $manifestName)
}

# Replaces the previous package's files with the new package's. Files listed in the previous
# manifest but absent from the new package are removed.
# -KeepAppSettings leaves the installed appsettings.json in place (settings that could not be migrated).
function Sync-PackageFiles([string] $Staging, [string] $Target, [switch] $KeepAppSettings) {
    $newFiles = Get-RelativeFiles $Staging | Where-Object { -not (Test-Preserved $_) }
    $manifestPath = Join-Path $Target $manifestName

    if (Test-Path $manifestPath) {
        $oldFiles = Get-Content -Path $manifestPath
        foreach ($stale in $oldFiles | Where-Object { $_ -and $_ -notin $newFiles -and -not (Test-Preserved $_) }) {
            $stalePath = Join-Path $Target $stale
            if (Test-Path $stalePath) { Remove-Item -Path $stalePath -Force }
        }
        # Only folders that held package files are emptied out. Data kept under the install folder
        # (a Deployment Worker's slots, a StoragePath placed there) is never walked: it is not the
        # package's, and its working copies can exceed MAX_PATH.
        $packageDirs = @($oldFiles | Where-Object { $_ } | ForEach-Object {
            $dir = Split-Path -Parent $_
            while ($dir) { $dir; $dir = Split-Path -Parent $dir }
        } | Select-Object -Unique)
        foreach ($dir in $packageDirs | Sort-Object Length -Descending) {
            $path = Join-Path $Target $dir
            if ((Test-Path -LiteralPath $path) -and -not (Get-ChildItem -LiteralPath $path -Force)) { Remove-Item -LiteralPath $path -Force }
        }
    }
    else {
        # Installed without this script: only the harness plugin folder, which older packages shipped
        # and current packages no longer do, is known to be package-owned.
        $pluginRoot = Join-Path $Target 'plugins'
        if (Test-Path $pluginRoot) { Remove-Item -Path $pluginRoot -Recurse -Force }
    }

    # Excluded by full source path, so only the root-level file is skipped.
    $keep = @($preservedNames) + $(if ($KeepAppSettings) { 'appsettings.json' })
    $excluded = @($keep | Where-Object { $_ -and (Test-Path (Join-Path $Target $_)) } | ForEach-Object { Join-Path $Staging $_ })
    $robocopyArgs = @($Staging, $Target, '/E', '/R:3', '/W:2', '/NFL', '/NDL', '/NJH', '/NJS', '/NP')
    if ($excluded.Count -gt 0) { $robocopyArgs += @('/XF') + $excluded }
    & robocopy.exe @robocopyArgs | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "Copying files to '$Target' failed (robocopy exit code $LASTEXITCODE)." }

    # A signed package does not start next to an executable it does not list (release integrity), so the ones a
    # manual install, an older flat worker, or anyone else left in the package's folders are removed.
    if (Test-Path -LiteralPath (Join-Path $Staging 'release-manifest.json')) {
        foreach ($folder in @($newFiles | ForEach-Object { Split-Path -Parent $_ } | Select-Object -Unique)) {
            foreach ($file in Get-ChildItem -LiteralPath $(if ($folder) { Join-Path $Target $folder } else { $Target }) -File) {
                $relative = if ($folder) { Join-Path $folder $file.Name } else { $file.Name }
                if ($file.Name -match '(?i)(\.dll|\.exe|\.deps\.json|\.runtimeconfig\.json)$' -and $relative -notin $newFiles -and -not (Test-Preserved $relative)) {
                    Remove-Item -LiteralPath $file.FullName -Force
                    Write-Note "Removed $relative from $Target`: it is not part of this release."
                }
            }
        }
    }

    [IO.File]::WriteAllLines($manifestPath, [string[]] $newFiles)
}

function Test-LauncherPackage($Item, [string] $Staging) {
    return $Item.Key -ne 'Server' -and (Test-Path (Join-Path $Staging "launcher\$launcherExe"))
}

# A worker package with launcher\ goes to versions\<version>, and its launcher to the install folder
# (install-manifest.txt then lists the launcher's files, so a flat install's package files are removed
# and data and settings stay). updates\state.json names the version; the one it replaces is kept to fall back
# to. A package without the launcher (an older release) is installed flat, undoing the layout.
# Returns the service's command line and executable.
function Install-PackageFiles($Item, [string] $Staging, [string] $Version, [switch] $KeepAppSettings) {
    $installDir = $Item.InstallDir
    $statePath = Join-Path $installDir $launcherStateName
    $versionsDir = Join-Path $installDir 'versions'
    if (-not (Test-LauncherPackage $Item $Staging)) {
        if (Test-Path $statePath) {
            Remove-DirectoryTree $versionsDir
            Remove-DirectoryTree (Join-Path $installDir 'updates')
        }
        Sync-PackageFiles $Staging $installDir -KeepAppSettings:$KeepAppSettings
        $exe = Join-Path $installDir $Item.Definition.Exe
        return [pscustomobject]@{ CommandLine = "`"$exe`""; ServiceExe = $exe; WorkerExe = $null }
    }

    $versionDir = Join-Path $versionsDir $Version
    $temporary = "$versionDir.staging"
    New-Item -ItemType Directory -Force -Path $versionsDir | Out-Null
    Remove-DirectoryTree $temporary
    & robocopy.exe $Staging $temporary /E /R:3 /W:2 /NFL /NDL /NJH /NJS /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "Copying files to '$temporary' failed (robocopy exit code $LASTEXITCODE)." }
    Remove-DirectoryTree $versionDir
    Move-DirectoryWithRetry $temporary $versionDir

    Sync-PackageFiles (Join-Path $versionDir 'launcher') $installDir

    # The version this one replaces is kept to fall back to; reinstalling the current version keeps its fallback.
    $state = try { Read-JsonFile $statePath } catch { $null }
    $previous = if (-not $state) { $null } elseif ("$($state.current)" -eq $Version) { "$($state.previous)" } else { "$($state.current)" }
    if (-not $previous -or $previous -eq $Version -or -not (Test-Path (Join-Path $versionsDir "$previous\$($Item.Definition.Exe)"))) {
        $previous = $null
    }

    # This run decides the version: a pending switch, a rolled-back version, and health markers no longer apply.
    $updatesDir = Join-Path $installDir 'updates'
    Remove-DirectoryTree $updatesDir
    New-Item -ItemType Directory -Force -Path $updatesDir | Out-Null
    Write-JsonFile $statePath ([ordered]@{ current = $Version; previous = $previous })
    foreach ($entry in Get-ChildItem -LiteralPath $versionsDir -Force) {
        if ($entry.Name -notin @($Version, $previous)) { Remove-DirectoryTree $entry.FullName }
    }

    $launcher = Join-Path $installDir $launcherExe
    return [pscustomobject]@{
        CommandLine = "`"$launcher`" --component $($Item.Key)"
        ServiceExe = $launcher
        WorkerExe = Join-Path $versionDir $Item.Definition.Exe
    }
}

# The worker stages versions and writes its switch files, and the launcher replaces updates\state.json, as the
# service account. LocalSystem already can; a service moved to its own account is granted Modify on versions\
# and updates\ only, never on the install folder.
function Test-LocalSystemAccount([string] $Account) {
    return -not $Account -or $Account -in @('LocalSystem', '.\LocalSystem', 'NT AUTHORITY\SYSTEM')
}

# The service manager writes a local account as ".\name", which neither icacls nor NTAccount resolves.
# Returns the account's SID, or $null when it does not resolve.
function Resolve-AccountSid([string] $Account) {
    $name = if ($Account -like '.\*') { "$env:COMPUTERNAME\$($Account.Substring(2))" } else { $Account }
    try { return ([Security.Principal.NTAccount] $name).Translate([Security.Principal.SecurityIdentifier]).Value }
    catch { return $null }
}

function Grant-LauncherAccess([string] $ServiceName, [string] $InstallDir) {
    $account = (Get-InstalledService $ServiceName).StartName
    if (Test-LocalSystemAccount $account) { return }
    $sid = Resolve-AccountSid $account
    foreach ($name in 'versions', 'updates') {
        $path = Join-Path $InstallDir $name
        New-Item -ItemType Directory -Force -Path $path | Out-Null
        if (-not $sid) {
            Write-Warning "Could not resolve the service account $account, so it was not granted Modify on '$path'; the worker cannot follow the server's version."
            continue
        }
        & icacls.exe $path /grant "*$($sid):(OI)(CI)M" | Out-Null
        if ($LASTEXITCODE -ne 0) { Write-Warning "Could not grant $account Modify on '$path'; the worker cannot follow the server's version." }
    }
}

# Kestrel:Endpoints overrides Urls. HTTP is preferred: it needs no trusted certificate for the local
# health check or for a worker on the same machine.
function Get-ListenUrl([string] $Directory) {
    $settings = Read-AppSettings $Directory
    $urls = @()
    $endpoints = Get-JsonValue $settings 'Kestrel:Endpoints'
    if ($endpoints) { $urls = @($endpoints.PSObject.Properties | ForEach-Object { $_.Value.Url } | Where-Object { $_ }) }
    if (-not $urls -and (Get-JsonValue $settings 'Urls')) { $urls = @((Get-JsonValue $settings 'Urls') -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    if (-not $urls) { return 'http://localhost:5000' }
    $url = @($urls | Where-Object { $_ -like 'http://*' }) + @($urls) | Select-Object -First 1
    return $url -replace '://(\*|\+|0\.0\.0\.0|\[::\])', '://localhost'
}

function Show-CrashLog([string] $Directory) {
    $crashLog = Join-Path $Directory 'crash.log'
    if ((Test-Path $crashLog) -and (Get-Item $crashLog).Length -gt 0) {
        Write-Host "    crash.log:" -ForegroundColor Yellow
        Get-Content -Path $crashLog -Tail 20 | ForEach-Object { Write-Host "      $_" -ForegroundColor Yellow }
    }
    $launcherLog = Join-Path $Directory 'logs\launcher.log'
    if (Test-Path $launcherLog) {
        Write-Host "    logs\launcher.log:" -ForegroundColor Yellow
        Get-Content -Path $launcherLog -Tail 10 | ForEach-Object { Write-Host "      $_" -ForegroundColor Yellow }
    }
}

# -WorkerExe: the worker a launcher runs. The launcher service stays running and restarts a worker that
# exits, so the worker's own process is what is checked.
# -SoloUpgrade: the first start backs up and upgrades the Solo data, which takes longer the more there is.
function Wait-ComponentHealthy([string] $Key, $Definition, [string] $Directory, [string] $WorkerExe, [switch] $SoloUpgrade) {
    $name = $Definition.ServiceName
    if ($Key -eq 'Server') {
        $url = Get-ListenUrl $Directory
        if ($url.StartsWith('http://')) {
            $ping = "$($url.TrimEnd('/'))/api/ping"
            $started = Get-Date
            $nextReport = 30
            $deadline = $started.AddMinutes($(if ($SoloUpgrade) { 120 } else { 2 }))
            while ((Get-Date) -lt $deadline) {
                if ((Get-Service -Name $name).Status -eq 'Stopped') { break }
                $elapsed = [int] ((Get-Date) - $started).TotalSeconds
                if ($SoloUpgrade -and $elapsed -ge $nextReport) {
                    Write-Note "The Server is backing up and upgrading the Solo data ($elapsed s so far)..."
                    $nextReport += 30
                }
                try {
                    if ((Invoke-WebRequest -Uri $ping -UseBasicParsing -TimeoutSec 5).StatusCode -eq 200) {
                        Write-Note "Health check passed: $ping"
                        return $true
                    }
                }
                catch { Start-Sleep -Seconds 2 }
            }
            Write-Warning "$($Definition.Label) did not answer $ping."
            Show-CrashLog $Directory
            return $false
        }
    }

    # Workers exit within seconds on a configuration error (for example a missing StoragePath).
    $startedAt = Get-Date
    Start-Sleep -Seconds 10
    $serviceRunning = (Get-Service -Name $name).Status -eq 'Running'
    $workerRunning = $true
    if ($serviceRunning -and $WorkerExe) {
        $crashLog = Join-Path $Directory 'crash.log'
        $crashed = (Test-Path $crashLog) -and (Get-Item $crashLog).LastWriteTime -gt $startedAt
        $workerRunning = -not $crashed -and [bool] (Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $WorkerExe })
    }
    if ($serviceRunning -and $workerRunning) {
        Write-Note "Service '$name' is running."
        return $true
    }
    if (-not $serviceRunning) { Write-Warning "Service '$name' is not running." }
    else { Write-Warning "Service '$name' runs, but its worker $WorkerExe keeps exiting." }
    Show-CrashLog $Directory
    return $false
}

function Save-VerifiedFile([string] $Url, [string] $Destination, [string] $Algorithm, [string] $ExpectedHash, [hashtable] $Headers = @{}) {
    $name = Split-Path -Leaf $Destination
    Write-Note "Downloading $name..."
    Invoke-WebRequest -Uri $Url -OutFile $Destination -UseBasicParsing -Headers (@{ 'User-Agent' = 'polygent-installer' } + $Headers)
    if (-not $ExpectedHash) {
        Write-Warning "No published digest for $name; integrity was not verified."
        return
    }
    if ((Get-FileHash -Path $Destination -Algorithm $Algorithm).Hash -ne $ExpectedHash) {
        throw "$Algorithm mismatch for $name. The download may be corrupted or tampered with."
    }
    Write-Note "$Algorithm verified."
}

# A token is optional: it is needed only for a private -Repository and raises the API rate limit.
# Taken from GITHUB_TOKEN, else from the GitHub CLI login of the account running the script.
function Get-GitHubAuthHeaders {
    if ($null -eq $script:GitHubToken) {
        $script:GitHubToken = $env:GITHUB_TOKEN
        if (-not $script:GitHubToken -and (Get-Command gh -ErrorAction SilentlyContinue)) {
            $script:GitHubToken = "$(& gh auth token 2>$null)".Trim()
        }
    }
    if ($script:GitHubToken) { return @{ 'Authorization' = "Bearer $script:GitHubToken" } }
    return @{}
}

function Get-GitHubRelease([string] $Repo, [string] $Tag) {
    $headers = @{ 'User-Agent' = 'polygent-installer'; 'Accept' = 'application/vnd.github+json' } + (Get-GitHubAuthHeaders)
    $uri = if ($Tag -eq 'latest') { "https://api.github.com/repos/$Repo/releases/latest" } else { "https://api.github.com/repos/$Repo/releases/tags/$Tag" }
    try { return Invoke-RestMethod -Uri $uri -Headers $headers }
    catch {
        $hint = if ((Get-GitHubAuthHeaders).Count -eq 0) { ' For a private repository, set GITHUB_TOKEN or sign in with the GitHub CLI (gh auth login).' } else { '' }
        throw "Could not find release '$Tag' in $Repo ($($_.Exception.Message)).$hint"
    }
}

function Save-GitHubAsset($Release, [string] $AssetName, [string] $Destination) {
    $asset = $Release.assets | Where-Object { $_.name -eq $AssetName } | Select-Object -First 1
    if (-not $asset) { throw "Release $($Release.tag_name) has no asset named '$AssetName'." }
    $digest = if ($asset.PSObject.Properties.Name -contains 'digest' -and "$($asset.digest)".StartsWith('sha256:')) { $asset.digest.Substring(7) } else { $null }
    $auth = Get-GitHubAuthHeaders
    if ($auth.Count -gt 0) {
        # Private assets are only served through the API endpoint; the browser URL returns 404.
        Save-VerifiedFile $asset.url $Destination 'SHA256' $digest ($auth + @{ 'Accept' = 'application/octet-stream' })
    }
    else {
        Save-VerifiedFile $asset.browser_download_url $Destination 'SHA256' $digest
    }
}

# Workers must run the same release as the server they connect to; the server's public
# /api/version reports it (when licensed). Returns $null when it cannot be determined.
function Get-ServerVersion([string] $Url) {
    try {
        $response = Invoke-RestMethod -Uri "$Url/api/version" -TimeoutSec 10
        if ($response.version) { return ([string] $response.version -split '\+')[0] }
    }
    catch { }
    return $null
}

function Invoke-Installer([string] $Path, [string[]] $Arguments) {
    $process = Start-Process -FilePath $Path -ArgumentList $Arguments -Wait -PassThru
    # 3010 / 1641: installed, restart required.
    if ($process.ExitCode -notin 0, 3010, 1641) { throw "$(Split-Path -Leaf $Path) failed with exit code $($process.ExitCode)." }
    return $process.ExitCode -ne 0
}

# Services run as LocalSystem, so only machine-wide state counts: the machine PATH, the registered
# .NET install location, and the default install folders. A per-user install of the admin running
# this script is invisible to the services.
function Update-SessionPath {
    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine')
}

function Test-DotNetRuntime {
    $registered = Get-ItemProperty -Path 'HKLM:\SOFTWARE\dotnet\Setup\InstalledVersions\x64' -Name InstallLocation -ErrorAction SilentlyContinue
    $roots = @([Environment]::GetEnvironmentVariable('DOTNET_ROOT', 'Machine'), $(if ($registered) { $registered.InstallLocation }), (Join-Path $env:ProgramFiles 'dotnet')) | Where-Object { $_ }
    foreach ($root in $roots) {
        $found = foreach ($framework in 'Microsoft.NETCore.App', 'Microsoft.AspNetCore.App') {
            @(Get-ChildItem -Path (Join-Path $root "shared\$framework") -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '10.*' }).Count -gt 0
        }
        if ($found -notcontains $false) { return $true }
    }
    return $false
}

function Get-GitVersion {
    $candidates = @([Environment]::GetEnvironmentVariable('Path', 'Machine') -split ';' | Where-Object { $_ } | ForEach-Object { Join-Path $_ 'git.exe' }) +
        (Join-Path $env:ProgramFiles 'Git\cmd\git.exe')
    $git = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $git) { return $null }
    $match = [regex]::Match((& $git --version), '(\d+)\.(\d+)\.(\d+)')
    if (-not $match.Success) { return $null }
    return [version]$match.Value
}

function Install-DotNetHostingBundle([string] $TempRoot) {
    $metadata = Invoke-RestMethod -Uri 'https://builds.dotnet.microsoft.com/dotnet/release-metadata/10.0/releases.json'
    $release = $metadata.releases | Where-Object { $_.'release-version' -eq $metadata.'latest-release' } | Select-Object -First 1
    if (-not $release) { $release = $metadata.releases[0] }
    # The Hosting Bundle carries both the .NET and ASP.NET Core runtimes; the standalone ASP.NET Core
    # installer does not include the .NET runtime it depends on.
    $file = $release.'aspnetcore-runtime'.files | Where-Object { $_.name -eq 'dotnet-hosting-win.exe' } | Select-Object -First 1
    if (-not $file) { throw "The .NET $($release.'release-version') release metadata has no Hosting Bundle installer." }

    $installer = Join-Path $TempRoot "dotnet-hosting-$($release.'release-version')-win.exe"
    Save-VerifiedFile $file.url $installer 'SHA512' $file.hash
    Write-Note "Running the .NET $($release.'release-version') Hosting Bundle installer..."
    return Invoke-Installer $installer @('/install', '/quiet', '/norestart')
}

function Install-Git([string] $TempRoot) {
    $release = Get-GitHubRelease 'git-for-windows/git' 'latest'
    $asset = $release.assets | Where-Object { $_.name -match '^Git-[\d.]+-64-bit\.exe$' } | Select-Object -First 1
    if (-not $asset) { throw "Git for Windows $($release.tag_name) has no 64-bit installer." }

    $installer = Join-Path $TempRoot $asset.name
    Save-GitHubAsset $release $asset.name $installer
    Write-Note "Running the Git for Windows $($release.tag_name) installer..."
    return Invoke-Installer $installer @('/VERYSILENT', '/NORESTART', '/NOCANCEL', '/SP-', '/SUPPRESSMSGBOXES', '/CLOSEAPPLICATIONS')
}

$minimumGit = [version]'2.29.0'

# Read-only checks against the System Requirements page. Returns which prerequisites are missing;
# everything else is reported as a warning because the install can still proceed.
function Test-SystemRequirements($Plan, [string] $WorkerServerUrl) {
    $newInstalls = @($Plan | Where-Object Action -eq 'Install')

    $build = [Environment]::OSVersion.Version.Build
    if ($build -lt 17763) { Write-Warning "Windows build $build is not supported. Use Windows 10/11 or Windows Server 2019 or later." }

    $cores = (Get-CimInstance -ClassName Win32_Processor | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum
    $memoryGb = [math]::Round((Get-CimInstance -ClassName Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 1)
    Write-Note "Hardware: $cores CPU cores, $memoryGb GB RAM."
    if ($cores -lt 2) { Write-Warning 'Polygent needs at least 2 CPU cores (4+ recommended).' }
    if ($memoryGb -lt 3.5) { Write-Warning 'Polygent needs at least 4 GB RAM (8+ GB recommended).' }

    foreach ($item in $newInstalls) {
        $free = Get-FreeSpaceGb $item.DataDir
        if ($null -ne $free -and $free -lt 10) { Write-Warning "$($item.Definition.Label): only $free GB free for $($item.DataDir); at least 10 GB is required (50+ GB recommended)." }
    }

    if ($newInstalls | Where-Object Key -eq 'Server') {
        $listener = Get-NetTCPConnection -LocalPort 5000 -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($listener) {
            $owner = (Get-Process -Id $listener.OwningProcess -ErrorAction SilentlyContinue).ProcessName
            Write-Warning "Port 5000 is already in use by '$owner'. Set 'Urls' in the Server appsettings.Production.json to another port after installation."
        }
    }

    # Workers connect outbound to the server; check that path now rather than after the service starts.
    if ($WorkerServerUrl -and ($Plan | Where-Object Key -ne 'Server')) {
        try {
            [void] (Invoke-WebRequest -Uri "$WorkerServerUrl/api/ping" -UseBasicParsing -TimeoutSec 10)
            Write-Note "Server reachable: $WorkerServerUrl"
        }
        catch {
            Write-Warning "Cannot reach $WorkerServerUrl/api/ping from this machine ($($_.Exception.Message)). The worker will keep retrying once installed."
        }
    }

    $needDotNet = -not (Test-DotNetRuntime)
    Write-Note ".NET 10 runtimes: $(if ($needDotNet) { 'missing' } else { 'installed' })."
    $gitVersion = Get-GitVersion
    $needGit = -not $gitVersion -or $gitVersion -lt $minimumGit
    Write-Note "Git: $(if (-not $gitVersion) { 'missing' } elseif ($needGit) { "$gitVersion (older than $minimumGit)" } else { "$gitVersion" })."

    if ($SkipPrerequisites -and ($needDotNet -or $needGit)) {
        throw 'Missing prerequisites. Install the .NET 10 Hosting Bundle (https://dotnet.microsoft.com/download/dotnet/10.0) and Git 2.29+ (https://git-scm.com/download/win), or run again without -SkipPrerequisites.'
    }
    return [pscustomobject]@{ DotNet = $needDotNet; Git = $needGit }
}

# Returns the names of the prerequisites installed in this run.
function Install-Prerequisites([string] $TempRoot, $Missing) {
    $installed = @()
    if ($Missing.DotNet) {
        [void] (Install-DotNetHostingBundle $TempRoot)
        if (-not (Test-DotNetRuntime)) { throw 'The .NET 10 Hosting Bundle installer finished, but the runtimes were not found.' }
        $installed += '.NET 10 Hosting Bundle'
    }
    if ($Missing.Git) {
        [void] (Install-Git $TempRoot)
        Update-SessionPath
        $gitVersion = Get-GitVersion
        if (-not $gitVersion -or $gitVersion -lt $minimumGit) { throw 'The Git for Windows installer finished, but Git was not found on the machine PATH.' }
        $installed += "Git $gitVersion"
    }
    return $installed
}

# Data grows with every working copy, so suggest the local drive with the most free space.
function Get-SuggestedDataRoot {
    $best = Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' | Sort-Object -Property FreeSpace -Descending | Select-Object -First 1
    if (-not $best -or $best.DeviceID -eq $env:SystemDrive) { return Join-Path $env:ProgramData 'Polygent' }
    return "$($best.DeviceID)\Polygent"
}

function Get-FreeSpaceGb([string] $Path) {
    $drive = [IO.Path]::GetPathRoot($Path).TrimEnd('\')
    $disk = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$drive'" -ErrorAction SilentlyContinue
    if ($disk) { return [math]::Floor($disk.FreeSpace / 1GB) }
    return $null
}

# The services run as LocalSystem, whose own profile has no command-line tool logins. The Claude Code
# login of the admin running this script can be shared instead, per host, in the UI's Agent Logins
# section (Polygent then also launches that account's own Claude CLI install). The script detects it
# and prints the folder to paste there in Next steps.
function Find-ClaudeLogin {
    $directory = Join-Path $env:USERPROFILE '.claude'
    $credentials = Join-Path $directory '.credentials.json'
    if (-not (Test-Path $credentials)) { return $null }
    $plan = $null
    try { $plan = (Get-Content -Raw -Path $credentials | ConvertFrom-Json).claudeAiOauth.subscriptionType } catch { }
    $cli = @(
        (Join-Path $env:USERPROFILE '.local\bin\claude.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\claude'),
        (Join-Path $env:APPDATA 'npm\claude.cmd')
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1
    return [pscustomobject]@{ Directory = $directory; Plan = $plan; CliFound = [bool] $cli }
}

function Get-StoragePath($Key, $Settings) {
    $path = if ($Key -eq 'DeployWorker') { 'Agent:StoragePath' } else { 'StoragePath' }
    return Get-JsonValue $Settings $path
}

# Whether the installed Server runs sessions itself. LocalHost:Enabled wins; without it the Server follows the default its
# first start recorded in settings.json (on for a new installation), which exists once the Server was healthy.
function Test-BuiltInHostOn([string] $InstallDir, [bool] $IsNewInstall) {
    $settings = Read-AppSettings $InstallDir
    $configured = Get-JsonValue $settings 'LocalHost:Enabled'
    if (-not [string]::IsNullOrWhiteSpace("$configured")) { return "$configured" -eq 'true' }
    $storagePath = Get-StoragePath 'Server' $settings
    if ($storagePath) {
        $recorded = Get-JsonValue (Read-JsonFile (Join-Path $storagePath 'settings.json')) 'BuiltInHostByDefault'
        if ($null -ne $recorded) { return [bool] $recorded }
    }
    return $IsNewInstall
}

function Show-ServerSessionHost([string] $InstallDir, [bool] $IsNewInstall) {
    $settingsPath = Join-Path $InstallDir $productionSettingsName
    if (Test-BuiltInHostOn $InstallDir $IsNewInstall) {
        Write-Warning "Server: the built-in host is on, so sessions run under the Server's own account. Anyone who can start a session could take over the Server."
        Write-Note 'To remove the risk, run sessions on licensed Session Workers under a separate account: on another machine, or on this one under a'
        Write-Note "low-privilege service account (not LocalSystem). Then turn the built-in host off: set LocalHost:Enabled to false in $settingsPath and restart the 'Polygent' service."
    }
    else {
        Write-Note 'Server: the built-in host is off, so sessions run only on Session Workers, which need a license. Until one is connected, starting a session fails.'
        Write-Note "Run a Session Worker on another machine, or on this one under its own low-privilege service account (not LocalSystem), so it cannot read the Server's data folder."
        Write-Note "To run sessions on the Server itself, under its own account, set LocalHost:Enabled to true in $settingsPath and restart the 'Polygent' service."
    }
}

# Polygent Solo keeps these names; SoloInstallerContractTests compares them with the product's.
$soloDatabaseName = 'polygent.db'
$soloLockSuffixes = @('.running', '.lock')
$soloBackupPattern = 'database-backups\solo-before-team-*'
$soloRunKey = 'Software\Microsoft\Windows\CurrentVersion\Run'
$soloRunValue = 'Polygent'
$profileListKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'

function Test-SamePath([string] $First, [string] $Second) {
    return [IO.Path]::GetFullPath($First).TrimEnd('\') -eq [IO.Path]::GetFullPath($Second).TrimEnd('\')
}

# Whose data a folder holds: 'Solo', 'Team' (also Solo data that a Team server already opened), or 'None'.
# Reads the database through the SQLite library of Windows, without changing it.
function Get-DataEdition([string] $Folder) {
    $database = Join-Path $Folder $soloDatabaseName
    if (-not (Test-Path -LiteralPath $database -PathType Leaf)) { return 'None' }
    if (-not ('PolygentInstaller.Sqlite' -as [type])) {
        Add-Type -Namespace PolygentInstaller -Name Sqlite -MemberDefinition @'
[DllImport("winsqlite3")] public static extern int sqlite3_open_v2(byte[] name, out IntPtr database, int flags, IntPtr vfs);
[DllImport("winsqlite3")] public static extern int sqlite3_busy_timeout(IntPtr database, int milliseconds);
[DllImport("winsqlite3")] public static extern int sqlite3_prepare_v2(IntPtr database, byte[] sql, int length, out IntPtr statement, IntPtr tail);
[DllImport("winsqlite3")] public static extern int sqlite3_step(IntPtr statement);
[DllImport("winsqlite3")] public static extern int sqlite3_column_int(IntPtr statement, int column);
[DllImport("winsqlite3")] public static extern int sqlite3_finalize(IntPtr statement);
[DllImport("winsqlite3")] public static extern int sqlite3_close(IntPtr database);
'@
    }
    $sqlite = [PolygentInstaller.Sqlite]
    $utf8 = New-Object Text.UTF8Encoding $false
    # Without a write-ahead log nothing else is needed, and an immutable open leaves no -wal and -shm files behind.
    $wal = Get-Item -LiteralPath "$database-wal" -Force -ErrorAction SilentlyContinue
    $name = ([Uri] $database).AbsoluteUri + $(if (-not $wal -or $wal.Length -eq 0) { '?immutable=1' })
    $sql = "SELECT SUM(name = '__PaidMigrationsHistory'), SUM(name = '__EFMigrationsHistory') FROM sqlite_master WHERE type = 'table'"
    $handle = [IntPtr]::Zero
    $statement = [IntPtr]::Zero
    try {
        $code = $sqlite::sqlite3_open_v2($utf8.GetBytes("$name`0"), [ref] $handle, 0x41, [IntPtr]::Zero)  # read-only, URI name
        if ($code -eq 0) {
            [void] $sqlite::sqlite3_busy_timeout($handle, 5000)
            $code = $sqlite::sqlite3_prepare_v2($handle, $utf8.GetBytes("$sql`0"), -1, [ref] $statement, [IntPtr]::Zero)
        }
        if ($code -eq 0) { $code = $sqlite::sqlite3_step($statement) }
        if ($code -ne 100) { throw "Could not read the database $database (SQLite error $code)." }
        if ($sqlite::sqlite3_column_int($statement, 0) -gt 0) { return 'Team' }
        if ($sqlite::sqlite3_column_int($statement, 1) -gt 0) { return 'Solo' }
        return 'None'
    }
    finally {
        [void] $sqlite::sqlite3_finalize($statement)
        [void] $sqlite::sqlite3_close($handle)
    }
}

# Where a Windows account's Solo keeps its data. Read from the account's profile and registry, because this window can run
# under another administrator's account. $null for an account without a profile here.
function Get-SoloUser([string] $Sid) {
    $profilePath = (Get-ItemProperty -LiteralPath "$profileListKey\$Sid" -ErrorAction SilentlyContinue).ProfileImagePath
    if (-not $profilePath) { return $null }
    $hive = "Registry::HKEY_USERS\$Sid"
    $variables = Get-ItemProperty -LiteralPath "$hive\Environment" -ErrorAction SilentlyContinue
    $setting = {
        param($name)
        if ("$($variables.$name)".Trim()) { return $variables.$name }
        return [Environment]::GetEnvironmentVariable($name, 'Machine')
    }
    $dataFolder = & $setting 'StoragePath'
    if (-not $dataFolder) {
        $appData = if ($Sid -eq [Security.Principal.WindowsIdentity]::GetCurrent().User.Value) { [Environment]::GetFolderPath('ApplicationData') }
            else { (Get-ItemProperty -LiteralPath "$hive\Volatile Environment" -ErrorAction SilentlyContinue).APPDATA }
        if (-not $appData) { $appData = Join-Path $profilePath 'AppData\Roaming' }
        $dataFolder = Join-Path $appData 'Polygent'
    }
    $transcripts = @((& $setting 'POLYGENT_HARNESS_DATA_DIR'), (& $setting 'Harness__DataDirectory'), (Join-Path $profilePath '.polygent\harness')) |
        Where-Object { $_ } | Select-Object -First 1
    return [pscustomobject]@{
        Name = Split-Path -Leaf $profilePath; Hive = $hive; DataFolder = $dataFolder; Transcripts = $transcripts
        CustomDatabase = [bool] (& $setting 'Database__ConnectionString')
    }
}

# The account whose Solo opens this folder: the person running the script, or another account of this machine.
function Find-SoloOwner([string] $Folder, $Person) {
    if ($Person -and (Test-SamePath $Person.DataFolder $Folder)) { return $Person }
    foreach ($sid in @((Get-ChildItem -LiteralPath $profileListKey).PSChildName) -match '^S-1-(5-21|12-1)-') {
        $user = Get-SoloUser $sid
        if ($user -and (Test-SamePath $user.DataFolder $Folder)) { return $user }
    }
    return $null
}

# Why a folder cannot be upgraded from Solo to Team, or $null when it can.
function Get-SoloDataProblem([string] $Folder, $Owner) {
    try { $edition = Get-DataEdition $Folder }
    catch { return $_.Exception.Message }
    if ($edition -eq 'Team') {
        return "The data in $Folder already belongs to Polygent Team. To use it again, start with an empty installation and enter this folder as the Server StoragePath."
    }
    if ($Owner -and $Owner.CustomDatabase) {
        return "The Polygent Solo of '$($Owner.Name)' keeps its database outside $Folder (Database__ConnectionString), which this script cannot upgrade."
    }
    if ($edition -ne 'Solo') { return "There is no Polygent Solo data in $Folder. Use the folder that Solo has as its StoragePath; it holds $soloDatabaseName." }
    return $null
}

# What the upgrade needs to know about the Solo data in a folder. Throws when the folder cannot be upgraded.
function New-SoloUpgrade([string] $Path, $Person) {
    $folder = [IO.Path]::GetFullPath($Path)
    $user = Find-SoloOwner $folder $Person
    $problem = Get-SoloDataProblem $folder $user
    if ($problem) { throw $problem }
    # A folder no account's Solo opens (a copy, for example) counts as the person's own, unless their Solo has other data.
    if (-not $user -and $Person -and -not (Test-Path -LiteralPath (Join-Path $Person.DataFolder $soloDatabaseName))) { $user = $Person }
    $transcripts = if ($user -and (Test-Path -LiteralPath $user.Transcripts -PathType Container)) { $user.Transcripts }
    return [pscustomobject]@{ Folder = $folder; User = $user; Transcripts = $transcripts }
}

# Asks what to do with the person's Solo data, or for the folder of other Solo data. $null starts with an empty installation.
function Read-SoloUpgrade($Person) {
    if ($Person -and (Test-Path -LiteralPath (Join-Path $Person.DataFolder $soloDatabaseName))) {
        $problem = Get-SoloDataProblem $Person.DataFolder $Person
        if (-not $problem) {
            Write-Host "Polygent Solo data of '$($Person.Name)' was found in $($Person.DataFolder)."
            $choice = Read-Choice 'Choose' @(
                'Upgrade this data to Team (it is backed up first; you close Solo, and it no longer starts at sign-in)',
                'Start with an empty Team installation (Solo and its data stay as they are)')
            if ($choice -like 'Upgrade*') { return New-SoloUpgrade $Person.DataFolder $Person }
            return $null
        }
        Write-Warning $problem
    }
    else { Write-Host 'No Polygent Solo data was found.' }
    while ($true) {
        $answer = Read-Value 'Folder of existing Polygent Solo data to upgrade (Enter to start with an empty installation)'
        if (-not $answer) { return $null }
        try { return New-SoloUpgrade $answer.Trim().Trim('"') $Person }
        catch { Write-Host "    $($_.Exception.Message)" -ForegroundColor Yellow }
    }
}

# Holds Solo's lock files, so no Polygent opens the data until they are released. $null while one has it open.
function Open-SoloDataHold([string] $Folder) {
    $database = Join-Path $Folder $soloDatabaseName
    $hold = @()
    try {
        foreach ($suffix in $soloLockSuffixes) { $hold += [IO.File]::Open("$database$suffix", 'OpenOrCreate', 'ReadWrite', 'None') }
        # A Solo older than the lock files has only the database itself open.
        [IO.File]::Open($database, 'Open', 'Read', 'None').Dispose()
        return , $hold
    }
    catch {
        $failure = $_.Exception.GetBaseException()
        Close-SoloDataHold $hold
        if (($failure.HResult -band 0xFFFF) -in 32, 33) { return $null }  # sharing or lock violation
        throw
    }
}

function Close-SoloDataHold($Hold) {
    foreach ($file in @($Hold)) { if ($file) { $file.Dispose() } }
}

# -LimitSeconds: how long to wait for Solo to close; 0 waits until it does (the person at the window can press Ctrl+C).
function Wait-SoloClosed([string] $Folder, [int] $LimitSeconds) {
    $started = Get-Date
    $nextReport = 0
    while ($true) {
        $hold = Open-SoloDataHold $Folder
        if ($hold) {
            Write-Note 'Polygent Solo is closed.'
            return , $hold
        }
        $elapsed = [int] ((Get-Date) - $started).TotalSeconds
        if ($LimitSeconds -and $elapsed -ge $LimitSeconds) {
            throw "Polygent Solo still has $Folder open. Quit it from its tray icon (closing its window is not enough), then run this script again. Nothing was changed."
        }
        if ($elapsed -ge $nextReport) {
            Write-Host '    Polygent Solo is open. Quit it to continue: right-click its tray icon and choose Quit. Closing its window is not enough.' -ForegroundColor Yellow
            $nextReport += 30
        }
        Start-Sleep -Milliseconds 500
    }
}

# Removes the value the Solo setup added, and nothing else that happens to carry its name.
function Stop-SoloAutoStart($User) {
    if (-not $User) { return }
    if (-not (Test-Path -LiteralPath $User.Hive)) {
        Write-Warning "'$($User.Name)' is not signed in to Windows, so Polygent Solo still starts at that account's sign-in. Sign in as '$($User.Name)' and turn off Polygent under Settings -> Apps -> Startup."
        return
    }
    $key = "$($User.Hive)\$soloRunKey"
    $command = (Get-ItemProperty -LiteralPath $key -Name $soloRunValue -ErrorAction SilentlyContinue).$soloRunValue
    if ("$command" -notlike '*--autostart*') { return }
    Remove-ItemProperty -LiteralPath $key -Name $soloRunValue
    Write-Note "Polygent Solo no longer starts when '$($User.Name)' signs in."
}

# The newest backup a Team server made of Solo data before it changed it, or $null.
function Get-SoloBackup([string] $Folder) {
    return Get-ChildItem -Path (Join-Path ([Management.Automation.WildcardPattern]::Escape($Folder)) $soloBackupPattern) -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notlike '*.partial' } | Sort-Object -Property Name | Select-Object -Last 1 -ExpandProperty FullName
}

# A new data folder must not bring Solo data along unasked: the Server would upgrade it.
function Get-EmptyInstallationProblem([string] $Folder) {
    if ((Get-DataEdition $Folder) -ne 'Solo') { return $null }
    return "$Folder holds Polygent Solo data. Choose another folder, or run this script again to upgrade that data to Team (choose to upgrade it, or pass -SoloDataFolder)."
}

function Show-SoloUpgrade($Solo, [string] $SettingsPath, [string] $ListenUrl, $Healthy) {
    if ($null -eq $Healthy) {
        Write-Note "Server: it is set up on the Solo data in $($Solo.Folder), and backs that data up when the 'Polygent' service first starts. The Server's log then names the backup."
    }
    elseif (-not $Healthy -and (Get-DataEdition $Solo.Folder) -ne 'Team') {
        Write-Warning "The Solo data in $($Solo.Folder) was not upgraded and is unchanged; the reason is above. Windows starts the 'Polygent' service again by itself. To keep using Solo, stop and disable that service first."
        return
    }
    else {
        Write-Note "Server: the Solo data in $($Solo.Folder) now belongs to Team."
        $backup = Get-SoloBackup $Solo.Folder
        if ($backup) {
            Write-Note "Backup of the Solo data: $backup"
            Write-Note '        Keep it: it is the only way back to Solo, and Polygent never deletes it. how-to-go-back-to-solo.txt in it has the steps.'
        }
    }
    Write-Note 'To finish the upgrade:'
    Write-Note "  1. Set up sign-in: set the Login provider and Login:InitialAdminEmail (the administrator's email) in $SettingsPath, then restart the 'Polygent' service."
    Write-Note "  2. Publish $ListenUrl through your HTTPS reverse proxy."
    Write-Note "  3. Sign in first with the administrator's account. It takes over the Solo user's data; nobody else can sign in before it."
    Write-Note "Sessions on the Server now run under the service's account, without the Git credentials and command-line sign-ins of the Solo user's Windows account."
}

# Reuses what this machine already knows: the public URL entered for a Server in this run, a URL an
# installed worker already connects to, or the local Server's listen address.
function Get-SuggestedServerUrl {
    if ($PublicUrl) { return $PublicUrl }
    $placeholders = @('https://localhost:5001', 'https://localhost:6457')
    foreach ($key in 'SessionWorker', 'DeployWorker') {
        $service = Get-InstalledService $definitions[$key].ServiceName
        if (-not $service) { continue }
        $settings = Read-AppSettings (Split-Path -Parent (Get-ServiceExePath $service))
        $url = Get-JsonValue $settings $(if ($key -eq 'DeployWorker') { 'Agent:MainServerUrl' } else { 'ApiUrl' })
        if ($url -and $url -notin $placeholders) { return $url }
    }
    $server = Get-InstalledService $definitions.Server.ServiceName
    if ($server) { return Get-ListenUrl (Split-Path -Parent (Get-ServiceExePath $server)) }
    if ($Components -contains 'Server') { return 'http://localhost:5000' }
    return $null
}

# The IPv4 address this machine reaches $Url from, which is the address the server sees when no proxy
# or NAT is in between. Connecting a UDP socket only picks the route; nothing is sent.
function Get-LocalAddressFor([string] $Url) {
    $uri = $null
    if (-not [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref] $uri)) { return $null }
    $socket = $null
    try {
        $address = [Net.Dns]::GetHostAddresses($uri.DnsSafeHost) | Where-Object AddressFamily -eq 'InterNetwork' | Select-Object -First 1
        if (-not $address) { return $null }
        $socket = [Net.Sockets.Socket]::new([Net.Sockets.AddressFamily]::InterNetwork, [Net.Sockets.SocketType]::Dgram, [Net.Sockets.ProtocolType]::Udp)
        $socket.Connect($address, $uri.Port)
        return $socket.LocalEndPoint.Address.ToString()
    }
    catch { return $null }
    finally { if ($socket) { $socket.Dispose() } }
}

#endregion

#region Preconditions

$SessionWorkerApiKey = ConvertTo-SecretValue $SessionWorkerApiKey 'SessionWorkerApiKey'
$DeployWorkerApiKey = ConvertTo-SecretValue $DeployWorkerApiKey 'DeployWorkerApiKey'
# The elevated relaunch below rebuilds its arguments from the bound parameters; keep keys encrypted there.
foreach ($name in 'SessionWorkerApiKey', 'DeployWorkerApiKey') {
    if ($PSBoundParameters.ContainsKey($name)) { $PSBoundParameters[$name] = Get-Variable -Name $name -ValueOnly }
}

[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# Resolved here because the elevated window starts in another folder and can run under another account.
if ($SoloDataFolder) { $PSBoundParameters['SoloDataFolder'] = $SoloDataFolder = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($SoloDataFolder) }
if (-not $SoloUserSid) { $PSBoundParameters['SoloUserSid'] = $SoloUserSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }

# Relaunch elevated (UAC prompt) with the same arguments. The new window stays open after the script
# ends so its output can be read.
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'Administrator rights are required; continuing in an elevated window (approve the UAC prompt).'
    try {
        Start-Process -FilePath (Get-Process -Id $PID).Path -Verb RunAs -WorkingDirectory (Split-Path -Parent $PSCommandPath) `
            -ArgumentList '-NoProfile', '-NoExit', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', (Get-RelaunchCommand $PSCommandPath $PSBoundParameters)
    }
    catch {
        Write-Host 'Elevation was cancelled; nothing was changed.' -ForegroundColor Yellow
        exit 1
    }
    exit 0
}

#endregion

#region Collect choices

$states = [ordered]@{}
foreach ($key in $definitions.Keys) { $states[$key] = Get-ComponentState $key }
$latestRelease = try { (Get-GitHubRelease $Repository 'latest').tag_name.TrimStart('v') } catch { $null }

Write-Host ''
Write-Host "Polygent on ${env:COMPUTERNAME}$(if ($latestRelease) { " (latest release: $latestRelease)" })"
$keys = @($definitions.Keys)
for ($i = 0; $i -lt $keys.Count; $i++) {
    $definition = $definitions[$keys[$i]]
    $state = $states[$keys[$i]]
    $detail = if ($state.Installed) { '{0,-9} {1,-9} {2}' -f $state.Status, $state.Version, $state.InstallDir } else { "Not installed - $($definition.Summary)" }
    Write-Host ('  {0}) {1,-18} {2}' -f ($i + 1), $definition.Label, $detail)
}
Write-Host ''

if (-not $Components) {
    while (-not $Components) {
        $answer = Read-Value 'Select components (numbers separated by commas)' '1'
        $picked = @($answer -split '[,\s]+' | Where-Object { $_ } | ForEach-Object {
            $n = 0
            if ([int]::TryParse($_, [ref] $n) -and $n -ge 1 -and $n -le $keys.Count) { $keys[$n - 1] } else { '?' }
        })
        if ($picked -contains '?' -or $picked.Count -eq 0) { Write-Host '    Invalid selection.' -ForegroundColor Yellow; continue }
        $Components = @($picked | Select-Object -Unique)
    }
}

# Components that are not installed get installed; installed ones are upgraded in place or uninstalled.
$plan = @(foreach ($key in $keys | Where-Object { $_ -in $Components }) {
    $definition = $definitions[$key]
    $state = $states[$key]
    $itemAction = 'Install'
    $dataDir = $null
    if ($state.Installed) {
        $itemAction = $Action
        if (-not $itemAction) {
            Write-Host "$($definition.Label) is installed ($($state.Version), $("$($state.Status)".ToLowerInvariant())):"
            $itemAction = Read-Choice 'Choose' @('Upgrade', 'Uninstall')
        }
        $dataDir = Get-StoragePath $key (Read-AppSettings $state.InstallDir)
    }
    elseif ($Action -eq 'Uninstall') {
        Write-Note "$($definition.Label) is not installed; skipping."
        continue
    }
    [pscustomobject]@{
        Key = $key; Definition = $definition; Service = $state.Service; Action = $itemAction
        InstallDir = $state.InstallDir; DataDir = $dataDir; InstalledVersion = $state.Version
        ScriptInstalled = [bool] ($state.Installed -and (Test-Path (Join-Path $state.InstallDir $manifestName)))
        RemoveData = $false; ServerId = $null; Solo = $null
    }
})
if ($plan.Count -eq 0) { Write-Host 'Nothing to do.'; exit 0 }

$active = @($plan | Where-Object Action -ne 'Uninstall')
$removals = @($plan | Where-Object Action -eq 'Uninstall')

foreach ($item in $removals) {
    if (-not $item.DataDir -or -not (Test-Path $item.DataDir)) { continue }
    if (-not (Test-SafeToDelete $item.DataDir)) {
        Write-Warning "$($item.Definition.Label) StoragePath '$($item.DataDir)' is a drive root or system folder; it will not be deleted."
        continue
    }
    $soloBackup = if ($item.Key -eq 'Server') { Get-SoloBackup $item.DataDir }
    if ($soloBackup) { Write-Warning "The Server StoragePath also holds the backup of your Polygent Solo data, the only way back to Solo: $soloBackup" }
    $item.RemoveData = if ($PSBoundParameters.ContainsKey('RemoveData')) { [bool] $RemoveData }
        else { Read-YesNo "Also delete the $($item.Definition.Label) StoragePath $($item.DataDir) (database, working copies, logs)? This cannot be undone." $false }
}

$newInstalls = @($plan | Where-Object Action -eq 'Install')
$newServer = $newInstalls | Where-Object Key -eq 'Server'
if ($SoloDataFolder -and -not $newServer) { throw '-SoloDataFolder needs a new Server: it does not apply to a Server that is already installed, or to workers.' }
if ($newInstalls.Count -gt 0) {
    if (-not $InstallRoot) { $InstallRoot = Read-Value 'Install folder for program files' (Join-Path $env:ProgramFiles 'Polygent') -Required }
    $InstallRoot = [IO.Path]::GetFullPath($InstallRoot)
    foreach ($item in $newInstalls) { $item.InstallDir = Join-Path $InstallRoot $item.Definition.Folder }
}

$newWorkers = @($newInstalls | Where-Object { $_.Key -ne 'Server' })

# A new Session Worker either connects to the server, or waits for the server to connect to it (for a
# server in a network that accepts no inbound connections). Upgrades keep the installed mode.
if ($newInstalls | Where-Object Key -eq 'SessionWorker') {
    if (-not $SessionWorkerConnectionMode) {
        Write-Host 'How does the Session Worker reach the server?'
        $choice = Read-Choice 'Choose' @(
            'Worker connects to server (host API key)',
            'Server connects to worker (one-time pairing code; for a server that accepts no inbound connections)')
        $SessionWorkerConnectionMode = if ($choice -like 'Server connects*') { 'ServerConnects' } else { 'WorkerConnects' }
    }
}
$serverConnectsWorker = [bool] ($newInstalls | Where-Object Key -eq 'SessionWorker') -and $SessionWorkerConnectionMode -eq 'ServerConnects'
# Workers that connect to the server need its URL; a worker the server connects to never contacts it.
$connectingWorkers = @($newWorkers | Where-Object { -not ($_.Key -eq 'SessionWorker' -and $serverConnectsWorker) })

if ($PublicUrl) { $PublicUrl = Assert-AbsoluteUrl $PublicUrl 'PublicUrl' }
elseif ($newInstalls | Where-Object Key -eq 'Server') {
    $fqdn = try { [Net.Dns]::GetHostEntry([string]'').HostName.ToLowerInvariant() } catch { $env:COMPUTERNAME.ToLowerInvariant() }
    $answer = Read-Value "Public HTTPS URL users browse to, e.g. https://$fqdn (Enter to set later)"
    if ($answer) { $PublicUrl = Assert-AbsoluteUrl $answer 'PublicUrl' }
}

if ($ServerUrl) { $ServerUrl = Assert-AbsoluteUrl $ServerUrl 'ServerUrl' }
elseif ($connectingWorkers.Count -gt 0) {
    $ServerUrl = Assert-AbsoluteUrl (Read-Value 'Polygent server URL the workers connect to' (Get-SuggestedServerUrl) -Required) 'ServerUrl'
}

if (-not $WorkerName -and $newWorkers.Count -gt 0) {
    $WorkerName = Read-Value 'Worker name shown on the Hosts page (unique per worker)' $env:COMPUTERNAME -Required
}

# A Deployment Worker installed before Agent:ServerId was required has none, and the server rejects its
# registration. The server's upgrade set each existing deploy host's ServerId to the IP address it had
# registered from, so that address keeps the host and its slots; any other value registers a new host.
foreach ($item in $active | Where-Object { $_.Key -eq 'DeployWorker' -and $_.Action -eq 'Upgrade' }) {
    $installed = Read-AppSettings $item.InstallDir
    if ("$(Get-JsonValue $installed 'Agent:ServerId')".Trim()) { continue }
    $url = if ($ServerUrl) { $ServerUrl } else { Get-JsonValue $installed 'Agent:MainServerUrl' }
    Write-Warning 'The Deployment Worker has no Agent:ServerId, so the server rejects its registration.'
    $item.ServerId = Read-Value 'Deployment Worker ServerId (enter the ServerId its host shows on the Hosts page to keep the host and its slots)' (Get-LocalAddressFor $url) -Required
}

# New workers need a key; upgrades keep the current one unless a replacement is passed as a parameter.
foreach ($key in 'SessionWorker', 'DeployWorker') {
    $item = $active | Where-Object Key -eq $key
    $variable = "${key}ApiKey"
    if (-not $item -or $item.Action -eq 'Upgrade' -or (Get-Variable -Name $variable -ValueOnly)) { continue }
    if ($key -eq 'SessionWorker' -and $serverConnectsWorker) { continue }
    $prompt = "$($item.Definition.Label) host API key (Hosts -> API Keys -> New API Key -> $(if ($key -eq 'DeployWorker') { 'Deploy Worker' } else { 'Session Worker' }))"
    Set-Variable -Name $variable -Value (Read-Secret $prompt)
}

# After every other question: a run that asked nothing so far, and got its data folder as a parameter, starts empty.
if ($newServer) {
    $soloPerson = Get-SoloUser $SoloUserSid
    if ($SoloDataFolder) { $newServer.Solo = New-SoloUpgrade $SoloDataFolder $soloPerson }
    elseif ($script:Prompted -or -not $DataRoot) { $newServer.Solo = Read-SoloUpgrade $soloPerson }
}

$suggestedDataRoot = if ($DataRoot) { [IO.Path]::GetFullPath($DataRoot) } elseif ($newInstalls.Count -gt 0) { Get-SuggestedDataRoot }
foreach ($item in $newInstalls) {
    if ($item.Solo) { $item.DataDir = $item.Solo.Folder }
    while (-not $item.DataDir) {
        $dataDir = Join-Path $suggestedDataRoot $item.Definition.Folder
        if (-not $DataRoot) {
            $free = Get-FreeSpaceGb $dataDir
            $hint = if ($null -ne $free) { ", $free GB free" } else { '' }
            $dataDir = Read-Value "$($item.Definition.Label) StoragePath (database, logs, working copies$hint)" $dataDir -Required
        }
        $dataDir = [IO.Path]::GetFullPath($dataDir)
        $problem = if ($item.Key -eq 'Server') { Get-EmptyInstallationProblem $dataDir }
        if (-not $problem) { $item.DataDir = $dataDir }
        elseif ($DataRoot) { throw $problem }
        else { Write-Host "    $problem" -ForegroundColor Yellow }
    }

    # A machine-wide variable wins over the folder written to the Server's settings.
    $machineStoragePath = [Environment]::GetEnvironmentVariable('StoragePath', 'Machine')
    if ($item.Key -eq 'Server' -and $machineStoragePath -and -not (Test-SamePath $machineStoragePath $item.DataDir) -and (Get-EmptyInstallationProblem $machineStoragePath)) {
        throw "The machine-wide environment variable StoragePath points to Polygent Solo data in $machineStoragePath, and the Server would open that instead of $($item.DataDir). Make it a variable of the Solo user's account only, or upgrade that data with -SoloDataFolder."
    }

    # Upgrades remove files of the previous package from the install folder, so data must live elsewhere.
    $installPrefix = $item.InstallDir.TrimEnd('\') + '\'
    if (($item.DataDir.TrimEnd('\') + '\').StartsWith($installPrefix, [StringComparison]::OrdinalIgnoreCase) -or
        $installPrefix.StartsWith($item.DataDir.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw "$($item.Definition.Label) StoragePath '$($item.DataDir)' must not overlap its install folder '$($item.InstallDir)'."
    }
}

# The Claude Code login is set per host in the UI; detect the admin's own login so Next steps can
# print the folder to paste there.
$sessionHosts = @($active | Where-Object { $_.Key -in 'Server', 'SessionWorker' })
$claudeLogin = if ($sessionHosts.Count -gt 0) { Find-ClaudeLogin } else { $null }

#endregion

$missingPrerequisites = [pscustomobject]@{ DotNet = $false; Git = $false }
$serverVersion = $null
$release = $null
$releaseVersion = $null
if ($active.Count -gt 0) {
    Write-Step 'Checking system requirements'
    $missingPrerequisites = Test-SystemRequirements $active $ServerUrl

    # Workers must run the same release as their server: an older worker is rejected by a newer server.
    # Unless -Version was given, install the server's release.
    if (($active | Where-Object Key -ne 'Server') -and -not ($active | Where-Object Key -eq 'Server')) {
        $versionUrl = if ($ServerUrl) { $ServerUrl } else { Get-SuggestedServerUrl }
        $serverVersion = if ($versionUrl) { Get-ServerVersion $versionUrl } else { $null }
        if (-not $serverVersion -and -not $versionUrl) {
            Write-Warning "No server URL to read the server version from (a worker the server connects to never contacts it). Workers must run the same release as the server; pass -Version with the server's release. Installing '$Version'."
        }
        elseif (-not $serverVersion) {
            Write-Warning "Could not read the server version from $versionUrl/api/version. Workers must run the same release as the server; installing '$Version'."
        }
        elseif (-not $PSBoundParameters.ContainsKey('Version')) {
            Write-Note "Server runs $serverVersion; installing the same release."
            $Version = $serverVersion
        }
        elseif ($Version.TrimStart('v') -ne $serverVersion) {
            Write-Warning "-Version $Version differs from the server's $serverVersion; the worker may be rejected by the server."
        }
    }

    try {
        $release = Get-GitHubRelease $Repository $(if ($Version -eq 'latest') { 'latest' } else { "v$($Version.TrimStart('v'))" })
    }
    catch {
        if ($serverVersion -and $Version -eq $serverVersion) {
            throw "The server runs $serverVersion, but $Repository has no v$serverVersion release. Publish it there, or pass -Repository with a repository that has it. ($($_.Exception.Message))"
        }
        throw
    }
    $releaseVersion = $release.tag_name.TrimStart('v')
}

Write-Step 'Plan'
$customAccounts = $false
foreach ($item in $plan) {
    $label = switch ($item.Action) {
        'Install' { "install v$releaseVersion" }
        'Upgrade' { if ($item.InstalledVersion -eq "v$releaseVersion") { "reinstall v$releaseVersion" } else { "upgrade $($item.InstalledVersion) -> v$releaseVersion" } }
        'Uninstall' { 'uninstall' }
    }
    Write-Host ("  {0,-18} {1}" -f $item.Definition.Label, $label)
    if ($item.Action -eq 'Uninstall') {
        $files = if ($item.ScriptInstalled) { 'service and program files removed' } else { 'service removed; program files kept (not installed by this script)' }
        Write-Host ("  {0,-18} {1}: {2}" -f '', $item.InstallDir, $files)
        if ($item.DataDir) { Write-Host ("  {0,-18} StoragePath {1}: {2}" -f '', $item.DataDir, $(if ($item.RemoveData) { 'DELETED' } else { 'kept' })) }
        continue
    }
    Write-Host ("  {0,-18} {1}" -f '', $item.InstallDir)
    if ($item.DataDir) { Write-Host ("  {0,-18} StoragePath: {1}" -f '', $item.DataDir) }
    if ($item.Solo) {
        Write-Host ("  {0,-18} Solo data: backed up, then upgraded to Team; waits until Solo is closed" -f '')
        if ($item.Solo.User) { Write-Host ("  {0,-18} Solo of '{1}': no longer starts at sign-in" -f '', $item.Solo.User.Name) }
    }
    if ($item.ServerId) { Write-Host ("  {0,-18} Agent:ServerId: {1} (was not set)" -f '', $item.ServerId) }
    # An upgrade changes the service's command line only; a service moved to its own account keeps it.
    $keptAccount = if ($item.Action -eq 'Upgrade') { (Get-InstalledService $item.Definition.ServiceName).StartName }
    if (-not (Test-LocalSystemAccount $keptAccount)) {
        $customAccounts = $true
        Write-Host ("  {0,-18} Service account: {1} (kept)" -f '', $keptAccount)
    }
    if ($item.Action -eq 'Upgrade' -and $item.Key -eq 'Server' -and -not $SkipCompaction) {
        Write-Host ("  {0,-18} SQLite database: backed up and compacted only for verified supporting releases (-SkipCompaction to skip)" -f '')
    }
}
if ($active.Count -gt 0) {
    Write-Host "  Release:           $releaseVersion ($Repository)"
    if ($customAccounts) { Write-Host '  Services:          automatic start, restart on failure; new services run as LocalSystem' }
    else { Write-Host '  Service account:   LocalSystem, automatic start, restart on failure' }
}
if ($PublicUrl) { Write-Host "  Public URL:        $PublicUrl" }
if ($ServerUrl -and $connectingWorkers.Count -gt 0) { Write-Host "  Server URL:        $ServerUrl" }
if ($serverConnectsWorker) {
    if ($SessionWorkerListenLocalOnly) {
        Write-Host "  Session Worker:    listens on 127.0.0.1:$SessionWorkerListenPort only, for a relay on this machine (no firewall rule)"
    }
    else {
        $listenAt = if ($SessionWorkerListenHostname) { "$($SessionWorkerListenHostname):$SessionWorkerListenPort (shared through HTTP.sys)" } else { "port $SessionWorkerListenPort" }
        Write-Host "  Session Worker:    the server connects to it at $listenAt (inbound firewall rule added)"
    }
}
if ($WorkerName -and $newWorkers.Count -gt 0) { Write-Host "  Worker name:       $WorkerName" }
$toInstall = @($(if ($missingPrerequisites.DotNet) { '.NET 10 Hosting Bundle' }), $(if ($missingPrerequisites.Git) { 'Git for Windows' })) | Where-Object { $_ }
if ($toInstall) { Write-Host "  Prerequisites:     will install $($toInstall -join ', ')" }

if ($script:Prompted -and -not (Read-YesNo 'Proceed?')) {
    Write-Host 'Cancelled; nothing was changed.'
    exit 0
}

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) "polygent-install-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $tempRoot | Out-Null
$results = @()
$installedPrerequisites = @()
$databaseBackup = $null
$soloHold = $null

try {
    if ($newServer.Solo) {
        Write-Step 'Waiting for Polygent Solo to close'
        $soloHold = Wait-SoloClosed $newServer.Solo.Folder $(if ($script:Prompted) { 0 } else { 300 })
    }
    if ($toInstall) {
        Write-Step 'Installing prerequisites'
        $installedPrerequisites = @(Install-Prerequisites $tempRoot $missingPrerequisites)
    }

    foreach ($item in $plan) {
        $definition = $item.Definition
        if ($item.Action -eq 'Uninstall') {
            Write-Step "Uninstalling $($definition.Label)"
            Uninstall-Component $item
            $results += [pscustomobject]@{ Item = $item; Healthy = $null; Action = 'Uninstall' }
            continue
        }
        $isUpgrade = $item.Action -eq 'Upgrade'
        Write-Step "$(if ($isUpgrade) { 'Upgrading' } else { 'Installing' }) $($definition.Label) $releaseVersion"

        $assetName = "$($definition.Asset)-$releaseVersion-win-x64.zip"
        $zipPath = Join-Path $tempRoot $assetName
        $staging = Join-Path $tempRoot $definition.Asset
        Save-GitHubAsset $release $assetName $zipPath
        Expand-Archive -Path $zipPath -DestinationPath $staging -Force
        Assert-ReleaseIntegrity $staging $definition.Asset $releaseVersion
        if (-not (Test-Path (Join-Path $staging $definition.Exe))) { throw "$assetName does not contain $($definition.Exe)." }
        $useLauncher = Test-LauncherPackage $item $staging

        $previousExe = Join-Path $(if ($isUpgrade) { Get-PackageDir $item.InstallDir } else { $item.InstallDir }) $definition.Exe
        $previous = if ($isUpgrade) { (Get-Item $previousExe -ErrorAction SilentlyContinue).VersionInfo.ProductVersion } else { $null }

        # Settings an older install kept in appsettings.json are found by comparing it with the
        # appsettings.json its release shipped, then moved to appsettings.Production.json. Done before
        # the service stops, since it may download the installed release.
        $keepAppSettings = $false
        $migrated = $null
        $currentPath = Join-Path $item.InstallDir 'appsettings.json'
        if ($isUpgrade -and (Test-Path $currentPath)) {
            $baseline = Read-JsonFile (Join-Path $item.InstallDir $baselineName)
            if (-not $baseline -and $previous) { $baseline = Get-ReleaseAppSettings ($previous -split '\+')[0] $definition $tempRoot }
            if ($baseline) {
                $migrated = Get-JsonOverrides (Read-JsonFile $currentPath) $baseline
            }
            elseif ($useLauncher) {
                # The worker then runs from versions\<version>, which never sees an appsettings.json kept here.
                throw "Could not find the appsettings.json that version '$previous' shipped, so the settings in $currentPath cannot be told from package defaults. Move your settings to $productionSettingsName, delete appsettings.json, and run this script again. Nothing was changed."
            }
            else {
                $keepAppSettings = $true
                Write-Warning "Could not find the appsettings.json that version '$previous' shipped, so the installed appsettings.json is kept as is and does not receive the new version's defaults. To switch to the upgrade-safe layout, move your settings to $productionSettingsName, delete appsettings.json, and run this script again."
            }
        }

        if ($isUpgrade) {
            if ($previous) { Write-Note "Installed version: $previous" }
            Stop-ComponentService $definition.ServiceName $item.InstallDir (Get-StopDrainSeconds $item)
        }
        else {
            if ((Test-Path $item.InstallDir) -and (Get-ChildItem -Path $item.InstallDir -Force)) {
                throw "Install folder '$($item.InstallDir)' is not empty and is not registered as the $($definition.Label) service. Choose another folder or empty it."
            }
            New-ProtectedDirectory $InstallRoot -AllowUsersRead
            New-ProtectedDirectory $item.InstallDir
            # Solo data keeps its permissions, so its Windows account can go back to Solo.
            if (-not $item.Solo) {
                New-ProtectedDirectory (Split-Path -Parent $item.DataDir) -AllowUsersRead
                New-ProtectedDirectory $item.DataDir
            }
        }

        $installed = Install-PackageFiles $item $staging $releaseVersion -KeepAppSettings:$keepAppSettings
        if (-not $keepAppSettings) { Copy-Item -Path (Join-Path $staging 'appsettings.json') -Destination (Join-Path $item.InstallDir $baselineName) -Force }

        # Fresh installs get the required values; upgrades change only what was passed explicitly.
        # Existing appsettings.Production.json values win over migrated ones.
        $productionPath = Join-Path $item.InstallDir $productionSettingsName
        $settings = Read-JsonFile $productionPath
        if (-not $settings) { $settings = [pscustomobject]@{} }
        $changed = -not $isUpgrade
        if ($migrated -and @($migrated.PSObject.Properties).Count -gt 0) {
            Merge-Json $settings $migrated
            $changed = $true
        }
        switch ($item.Key) {
            'Server' {
                if (-not $isUpgrade) { Set-JsonValue $settings 'StoragePath' $item.DataDir }
                # Solo keeps its transcripts in its user's profile; the service's own profile has none.
                if ($item.Solo -and $item.Solo.Transcripts) { Set-JsonValue $settings 'Harness:DataDirectory' $item.Solo.Transcripts }
                if ($PublicUrl) {
                    Set-JsonValue $settings 'ClientUrl' $PublicUrl
                    Set-JsonValue $settings 'Login:ClientUrl' $PublicUrl
                    $changed = $true
                }
            }
            'SessionWorker' {
                if (-not $isUpgrade) { Set-JsonValue $settings 'StoragePath' $item.DataDir }
                if ($WorkerName) { Set-JsonValue $settings 'DisplayHostname' $WorkerName; $changed = $true }
                if ($SessionWorkerConnectionMode -and ($PSBoundParameters.ContainsKey('SessionWorkerConnectionMode') -or -not $isUpgrade)) {
                    Set-JsonValue $settings 'ConnectionMode' $SessionWorkerConnectionMode
                    $changed = $true
                }
                if ($SessionWorkerConnectionMode -eq 'ServerConnects') {
                    if ($PSBoundParameters.ContainsKey('SessionWorkerListenPort') -or -not $isUpgrade) { Set-JsonValue $settings 'ListenPort' $SessionWorkerListenPort; $changed = $true }
                    if ($SessionWorkerListenHostname) { Set-JsonValue $settings 'ListenHostname' $SessionWorkerListenHostname; $changed = $true }
                    if ($SessionWorkerListenCertificate) { Set-JsonValue $settings 'ListenCertificate' $SessionWorkerListenCertificate; $changed = $true }
                    if ($PSBoundParameters.ContainsKey('SessionWorkerListenLocalOnly')) { Set-JsonValue $settings 'ListenLocalOnly' ([bool]$SessionWorkerListenLocalOnly); $changed = $true }
                }
                else {
                    if ($ServerUrl) { Set-JsonValue $settings 'ApiUrl' $ServerUrl; $changed = $true }
                    if ($SessionWorkerApiKey) { Set-JsonValue $settings 'ApiKey' (ConvertTo-PlainText $SessionWorkerApiKey); $changed = $true }
                }
            }
            'DeployWorker' {
                # ServerId is the host's identity; changing it on upgrade would register a new host.
                if (-not $isUpgrade) {
                    Set-JsonValue $settings 'Agent:StoragePath' $item.DataDir
                    Set-JsonValue $settings 'Agent:ServerId' $WorkerName
                }
                elseif ($item.ServerId) { Set-JsonValue $settings 'Agent:ServerId' $item.ServerId; $changed = $true }
                if ($WorkerName) { Set-JsonValue $settings 'Agent:Name' $WorkerName; $changed = $true }
                if ($ServerUrl) { Set-JsonValue $settings 'Agent:MainServerUrl' $ServerUrl; $changed = $true }
                if ($DeployWorkerApiKey) { Set-JsonValue $settings 'Agent:ApiKey' (ConvertTo-PlainText $DeployWorkerApiKey); $changed = $true }
            }
        }
        if ($changed) { Write-JsonFile $productionPath $settings }

        if (-not $isUpgrade) {
            if ($item.Solo) { Stop-SoloAutoStart $item.Solo.User }
            New-Service -Name $definition.ServiceName -BinaryPathName $installed.CommandLine -DisplayName $definition.DisplayName `
                -Description $definition.DisplayName -StartupType Automatic | Out-Null
            Write-Note "Registered service '$($definition.ServiceName)' (LocalSystem, automatic start)."
        }
        elseif ($item.Key -ne 'Server') {
            Set-ServiceCommandLine $definition.ServiceName $installed.CommandLine $installed.ServiceExe
        }
        if ($installed.WorkerExe) { Grant-LauncherAccess $definition.ServiceName $item.InstallDir }
        & sc.exe failure $definition.ServiceName reset= 86400 actions= restart/60000/restart/60000/restart/60000 | Out-Null

        # The server connects to this worker, so Windows Firewall must let it in on the listen port.
        # Through HTTP.sys (a host name) the connection belongs to Windows itself, not to the worker's
        # program, and under the launcher the worker's path changes with each version it switches to,
        # so those rules are for the port alone. A local-only worker is reached through a relay on this
        # machine, so it needs no rule.
        $listenSettings = if ($item.Key -eq 'SessionWorker') { Read-AppSettings $item.InstallDir } else { $null }
        $listenLocalOnly = $listenSettings -and "$(Get-JsonValue $listenSettings 'ListenLocalOnly')" -eq 'True'
        if ($listenLocalOnly -and "$(Get-JsonValue $listenSettings 'ConnectionMode')" -eq 'ServerConnects') {
            Write-Note 'The Session Worker listens on 127.0.0.1 only (ListenLocalOnly), so no inbound firewall rule was added.'
        }
        if ($listenSettings -and -not $listenLocalOnly -and "$(Get-JsonValue $listenSettings 'ConnectionMode')" -eq 'ServerConnects') {
            $listenPort = Get-JsonValue $listenSettings 'ListenPort'
            if (-not $listenPort) { $listenPort = 443 }
            if (Get-JsonValue $listenSettings 'ListenHostname') {
                $ruleName = "Polygent Session Worker (port $listenPort, HTTP.sys)"
                $ruleProgram = @{}
            }
            else {
                $ruleName = "Polygent Session Worker (port $listenPort)"
                $ruleProgram = if ($installed.WorkerExe) { @{} } else { @{ Program = $installed.ServiceExe } }
            }
            $rule = Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue
            if (-not $rule) {
                New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Action Allow -Protocol TCP `
                    -LocalPort $listenPort @ruleProgram | Out-Null
                Write-Note "Added the inbound firewall rule '$ruleName'."
            }
            elseif ($installed.WorkerExe -and ($rule | Get-NetFirewallApplicationFilter).Program -ne 'Any') {
                $rule | Get-NetFirewallApplicationFilter | Set-NetFirewallApplicationFilter -Program Any
                Write-Note "The inbound firewall rule '$ruleName' now admits the port whichever worker version runs."
            }
        }

        if ($isUpgrade -and $item.Key -eq 'Server' -and -not $SkipCompaction) {
            $compaction = Invoke-DatabaseCompaction $item $releaseVersion
            if ($compaction -and $compaction.BackupPath) { $databaseBackup = $compaction.BackupPath }
            if ($compaction -and $compaction.ExitCode -eq 2) {
                Write-Warning "The SQLite database could not be verified after compaction, so the '$($definition.ServiceName)' service was not started. Keep it stopped, replace the database file with the backup printed above, delete the database's -wal and -shm files, then start the service."
                $results += [pscustomobject]@{ Item = $item; Healthy = $false; Action = $item.Action }
                continue
            }
            if ($compaction -and $compaction.ExitCode -ne 0) {
                Write-Warning 'Database compaction did not complete (see the reason above); the database is intact and the upgrade continues.'
            }
        }

        $healthy = $null
        if (-not $NoStart) {
            try {
                if ($item.Solo) {
                    Close-SoloDataHold $soloHold
                    $soloHold = $null
                }
                Start-Service -Name $definition.ServiceName
                $healthy = Wait-ComponentHealthy $item.Key $definition $item.InstallDir $installed.WorkerExe -SoloUpgrade:([bool] $item.Solo)
            }
            catch {
                Write-Warning "Service '$($definition.ServiceName)' failed to start: $($_.Exception.Message)"
                Show-CrashLog $item.InstallDir
                $healthy = $false
            }
        }
        $results += [pscustomobject]@{ Item = $item; Healthy = $healthy; Action = $item.Action }
    }
}
finally {
    Close-SoloDataHold $soloHold
    Remove-Item -Path $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

#region Summary

Write-Step 'Done'
foreach ($result in $results) {
    $item = $result.Item
    $status = if ($result.Action -eq 'Uninstall') { 'uninstalled' } elseif ($null -eq $result.Healthy) { 'not started' } elseif ($result.Healthy) { 'running' } else { 'NOT HEALTHY' }
    Write-Host ("  {0,-18} {1,-12} {2}" -f $item.Definition.Label, $status, $item.InstallDir)
}

Write-Host ''
Write-Host 'Next steps:'
foreach ($result in $results | Where-Object { $_.Action -eq 'Install' }) {
    $item = $result.Item
    $settingsPath = Join-Path $item.InstallDir $productionSettingsName
    switch ($item.Key) {
        'Server' {
            if ($item.Solo) { Show-SoloUpgrade $item.Solo $settingsPath (Get-ListenUrl $item.InstallDir) $result.Healthy }
            else {
                Write-Note "Server: set the Login provider, Login:InitialAdminEmail, and Database in $settingsPath, then restart the 'Polygent' service."
                Write-Note "        Publish $(Get-ListenUrl $item.InstallDir) through your HTTPS reverse proxy. The Login:InitialAdminEmail account signs in first and becomes Admin."
            }
        }
        'SessionWorker' {
            if ($SessionWorkerConnectionMode -eq 'ServerConnects') {
                # The worker shows a one-time code; the server uses it to pair and then connects to the worker.
                # Under the launcher, the launcher runs the installed worker version with the arguments.
                $exe = Join-Path $item.InstallDir $item.Definition.Exe
                $pairArgs = @('--pair-code')
                if (Test-Path (Join-Path $item.InstallDir $launcherStateName)) {
                    $exe = Join-Path $item.InstallDir $launcherExe
                    $pairArgs = @('--component', 'SessionWorker', '--pair-code')
                }
                $output = & $exe @pairArgs 2>&1
                if ($LASTEXITCODE -eq 0) {
                    Write-Note 'Session Worker: on the Hosts page choose Add Worker, enter this worker''s address and the pairing code:'
                    $output | ForEach-Object { Write-Host "      $_" -ForegroundColor Green }
                    Write-Note "        For a new code later, run: & '$exe' $($pairArgs -join ' ')"
                }
                else {
                    Write-Warning "Could not issue a pairing code: $($output -join ' '). Run '$exe' $($pairArgs -join ' ') once the service runs."
                }
            }
            else {
                Write-Note 'Session Worker: approve the host on the Hosts page.'
            }
        }
        'DeployWorker' {
            Write-Note 'Deployment Worker: approve the host on the Hosts page, then create deploy templates and slots.'
        }
    }
}
# Say where sessions run, and the risk of the built-in host, after each install or upgrade.
foreach ($result in $results | Where-Object { $_.Action -ne 'Uninstall' -and $_.Item.Key -eq 'Server' }) {
    Show-ServerSessionHost $result.Item.InstallDir ($result.Action -eq 'Install')
}
if ($results | Where-Object { $_.Action -eq 'Upgrade' -and $_.Item.Key -eq 'Server' }) {
    Write-Note 'Workers: those installed with the worker launcher switch to the new version by themselves within minutes. Run this script once on any worker host the Hosts page still flags.'
}
if ($databaseBackup) {
    Write-Note "Server: compaction kept a verified database backup at $databaseBackup. Delete it, and older backups in its folder, once the upgraded Server runs normally."
}
foreach ($result in $results | Where-Object { $_.Action -eq 'Uninstall' -and $_.Item.Key -ne 'Server' }) {
    Write-Note "$($result.Item.Definition.Label): delete this machine's host on the Hosts page, and revoke its host API key."
}
if (@($results | Where-Object { $_.Action -ne 'Uninstall' -and $_.Item.Key -in 'Server', 'SessionWorker' }).Count -gt 0) {
    $loginLocation = "the host's Agent Logins section (Hosts page, or Harness -> Settings in the open-source edition)"
    if ($claudeLogin) {
        $details = @($(if ($claudeLogin.Plan) { "$($claudeLogin.Plan) plan" }), $(if (-not $claudeLogin.CliFound) { 'CLI not found' })) | Where-Object { $_ }
        $suffix = if ($details) { " ($($details -join ', '))" } else { '' }
        Write-Note "Claude Code models: to run them with ${env:USERNAME}'s Claude subscription$suffix, set Claude Code Login Folder to $($claudeLogin.Directory) in $loginLocation."
    }
    else {
        Write-Note "Claude Code models: sign in with 'claude auth login', then set Claude Code Login Folder to that account's .claude folder in $loginLocation."
    }
    Write-Note 'Check Backend readiness on the Hosts page for the status of every command-line model.'
}
if ($installedPrerequisites.Count -gt 0) {
    Write-Warning "Installed in this run: $($installedPrerequisites -join ', '). Restart Windows at the next opportunity; services only see the updated PATH after a restart."
}
if (@($results | Where-Object { $_.Healthy -eq $false }).Count -gt 0) {
    Write-Warning 'At least one component is not healthy. Check crash.log in its install folder and the logs folder under its StoragePath.'
    exit 1
}
exit 0

#endregion
