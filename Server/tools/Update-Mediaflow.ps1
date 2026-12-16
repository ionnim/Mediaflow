[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$JellyfinData,
    [Parameter(Mandatory = $true)][string]$BackupRoot,
    [string]$TracearrBackup,
    [string]$TracearrCsv,
    [string]$TracearrImage,
    [string]$TracearrContainer = 'tracearr-db',
    [string]$JellyfinUrl,
    [switch]$PluginOnly,
    [switch]$EnableServerIndex,
    [string]$HarrierModel,
    [switch]$EnableModelMirror,
    [long]$ModelQuotaBytes
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if ($EnableServerIndex -and -not $PSBoundParameters.ContainsKey('PluginOnly') -and
    -not ($TracearrBackup -or $TracearrCsv -or $TracearrImage)) { $PluginOnly = $true }
if ($TracearrBackup -and $TracearrCsv) { throw 'Choose the Tracearr backup or the exported CSV.' }
if ($PluginOnly -and ($TracearrBackup -or $TracearrCsv -or $TracearrImage)) {
    throw 'The plugin-only update does not take a Tracearr source.'
}
if ($PSBoundParameters.ContainsKey('ModelQuotaBytes') -and $ModelQuotaBytes -le 0) {
    throw 'ModelQuotaBytes must be positive.'
}
$Data = (Resolve-Path -LiteralPath $JellyfinData).Path.TrimEnd('\')
$Backups = [IO.Path]::GetFullPath($BackupRoot).TrimEnd('\')
if ($Backups.Equals($Data, [StringComparison]::OrdinalIgnoreCase) -or
    $Backups.StartsWith($Data + '\', [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Keep rollback copies outside the Jellyfin Data directory.'
}
$pluginGuid = [guid]'61d43891-8aa9-4225-ba91-a091eace7262'
$metaPath = Join-Path $PSScriptRoot 'meta.json'
$dllPath = Join-Path $PSScriptRoot 'Mediaflow.Plugin.dll'
$meta = Get-Content -LiteralPath $metaPath -Raw | ConvertFrom-Json
$assemblyPaths = @($dllPath)
if ($meta.assemblies -contains 'HtmlAgilityPack.dll') {
    $parserPath = Join-Path $PSScriptRoot 'HtmlAgilityPack.dll'
    if (-not (Test-Path -LiteralPath $parserPath -PathType Leaf)) { throw 'The packaged HTML parser is missing.' }
    $assemblyPaths += $parserPath
}
if ([guid]$meta.guid -ne $pluginGuid -or $meta.targetAbi -ne '12.4.0.0' -or
    [version]$meta.version -lt [version]'0.4.2.0' -or -not (Test-Path -LiteralPath $dllPath -PathType Leaf)) {
    throw 'Use the Mediaflow Windows package for Jellyfin 12.4, version 0.4.2.0 or later.'
}
$plugins = Join-Path $Data 'plugins'
$configDir = Join-Path $plugins 'configurations'
$enhancedSettings = Join-Path $configDir 'Jellyfin.Plugin.JellyfinEnhanced.xml'
$enhancedReviews = Join-Path $configDir 'Jellyfin.Plugin.JellyfinEnhanced\reviews.json'
if ($HarrierModel -and -not $EnableServerIndex) { throw 'Use -HarrierModel with -EnableServerIndex.' }
$indexUpdate = $PluginOnly -and $EnableServerIndex
if (-not $indexUpdate -and (-not (Test-Path -LiteralPath $enhancedSettings -PathType Leaf) -or
    -not (Test-Path -LiteralPath $enhancedReviews -PathType Leaf))) {
    throw 'Jellyfin Enhanced reviews.json and its configuration were not found in this data directory.'
}

if (-not $JellyfinUrl) {
    $port = 8096
    $base = ''
    $networkPath = Join-Path $Data 'config\network.xml'
    if (Test-Path -LiteralPath $networkPath -PathType Leaf) {
        [xml]$settings = Get-Content -LiteralPath $networkPath -Raw
        $portNode = $settings.SelectSingleNode('/*/InternalHttpPort')
        $baseNode = $settings.SelectSingleNode('/*/BaseUrl')
        if ($portNode -and $portNode.InnerText) { $port = [int]$portNode.InnerText }
        if ($baseNode -and $baseNode.InnerText) { $base = '/' + $baseNode.InnerText.Trim('/') }
    }
    $JellyfinUrl = 'http://127.0.0.1:' + $port + $base
}
$uri = [Uri]$JellyfinUrl
if (-not $uri.IsLoopback -or $uri.Scheme -notin @('http','https')) { throw 'Use a Jellyfin loopback URL.' }
$baseUrl = $uri.AbsoluteUri.TrimEnd('/')

function Invoke-PythonTool([string]$Name, [string[]]$Arguments) {
    & py -3 -B (Join-Path $PSScriptRoot "tools\$Name") @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Name failed (exit $LASTEXITCODE)." }
}

function Wait-ForMediaflow([bool]$CheckPlugin) {
    $deadline = (Get-Date).AddSeconds(75)
    do {
        try {
            $info = Invoke-RestMethod -Uri "$baseUrl/System/Info/Public" -TimeoutSec 3 -ErrorAction Stop
        } catch {
            Start-Sleep -Seconds 2
            continue
        }
        if ($info.Version -ne '12.4.0') { throw 'The local Jellyfin endpoint is not version 12.4.0.' }
        if (-not $CheckPlugin) { return $info }
        try {
            $reply = Invoke-WebRequest -UseBasicParsing -Uri "$baseUrl/Mediaflow/v1/capabilities" -TimeoutSec 3
            if ($reply.StatusCode -eq 401) { return }
        } catch {
            $response = $_.Exception.PSObject.Properties['Response']
            if ($response -and $response.Value -and [int]$response.Value.StatusCode -eq 401) { return }
        }
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $deadline)
    throw 'The local Jellyfin endpoint or the Mediaflow API did not become ready.'
}

function Set-MediaflowConfiguration([string]$Config, [string]$NewFile) {
    $document = New-Object System.Xml.XmlDocument
    $document.PreserveWhitespace = $true
    if (Test-Path -LiteralPath $Config -PathType Leaf) {
        $document.Load($Config)
    } else {
        $document.LoadXml('<Configuration/>')
    }
    if ($document.DocumentElement.Name -ne 'Configuration') { throw 'Unexpected Mediaflow XML configuration.' }
    $values = @{}
    if (-not $indexUpdate) { $values.EnableEnhancedReviewSync = 'true' }
    if ($EnableModelMirror) { $values.EnableModelMirror = 'true' }
    if ($ModelQuotaBytes -gt 0) { $values.ModelQuotaBytes = $ModelQuotaBytes.ToString([Globalization.CultureInfo]::InvariantCulture) }
    foreach ($entry in $values.GetEnumerator()) {
        $field = $document.DocumentElement.SelectSingleNode($entry.Key)
        if (-not $field) {
            $field = $document.CreateElement($entry.Key)
            [void]$document.DocumentElement.AppendChild($field)
        }
        $field.InnerText = $entry.Value
    }
    $document.Save($NewFile)
    if (Test-Path -LiteralPath $Config -PathType Leaf) {
        [IO.File]::Replace($NewFile, $Config, [NullString]::Value)
    } else {
        Move-Item -LiteralPath $NewFile -Destination $Config
    }
}

$lock = [System.Threading.Mutex]::new($false, 'MediaflowJellyfinServerUpgrade')
$locked = $false
$work = Join-Path ([IO.Path]::GetTempPath()) ('mediaflow-upgrade-' + [guid]::NewGuid().ToString('N'))
try {
    $locked = $lock.WaitOne(0)
    if (-not $locked) { throw 'A Mediaflow upgrade is already running.' }
    $service = Get-Service -Name 'JellyfinServer'
    if ($service.Status -ne 'Running') { throw 'Start JellyfinServer before running the update.' }
    $instance = Wait-ForMediaflow $false
    $serverId = [guid]$instance.Id
    if ($serverId -eq [guid]::Empty) { throw 'Jellyfin returned an empty server ID.' }
    $serverId = $serverId.ToString('N')
    $oldPackages = @(Get-ChildItem -LiteralPath $plugins -Directory | Where-Object {
        if ($_.Name -notlike 'Mediaflow*') { return $false }
        $manifest = Join-Path $_.FullName 'meta.json'
        if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) { return $false }
        $previous = Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json
        if ([guid]$previous.guid -ne $pluginGuid) { return $false }
        if ([version]$previous.version -gt [version]$meta.version) { throw 'A newer Mediaflow release is already installed.' }
        return $true
    })
    if ($oldPackages.Count -eq 0) { throw 'No existing Mediaflow installation was found.' }
    if ($EnableServerIndex) {
        if (-not [Environment]::Is64BitProcess -or $env:PROCESSOR_ARCHITECTURE -ne 'AMD64') {
            throw 'Harrier requires Windows x64 and 64-bit PowerShell.'
        }
        foreach ($name in @('MEDIAFLOW_HARRIER_WORKER','MEDIAFLOW_HARRIER_MODEL')) {
            if ([Environment]::GetEnvironmentVariable($name, 'Machine')) {
                throw "Existing custom $name overrides automatic setup. Check the service settings first."
            }
        }
        if (-not (Test-Path -LiteralPath (Join-Path $Data "data\mediaflow\$serverId\mediaflow.db") -PathType Leaf)) {
            throw 'The selected data directory does not contain this server''s Mediaflow database.'
        }
        if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'tools\prepare_harrier.py') -PathType Leaf)) {
            throw 'Use the Windows Harrier package for this installation.'
        }
        $runtime = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'Mediaflow\Harrier'
        $mirror = Join-Path $Data "data\mediaflow\$serverId\models"
        $prepare = @('--install', $runtime, '--mirror', $mirror)
        if ($HarrierModel) { $prepare += @('--model', (Resolve-Path -LiteralPath $HarrierModel).Path) }
        Invoke-PythonTool 'prepare_harrier.py' $prepare
    }
    [void](New-Item -ItemType Directory -Path $work)
    if (-not $PluginOnly) {
        if (-not $TracearrCsv) {
            $TracearrCsv = Join-Path $work 'tracearr-history.csv'
            $export = @('--jellyfin-data', $Data, '--server-id', $serverId, '--output', $TracearrCsv, '--container', $TracearrContainer)
            if ($TracearrBackup) { $export += @('--backup', (Resolve-Path -LiteralPath $TracearrBackup).Path) }
            if ($TracearrImage) { $export += @('--image', $TracearrImage) }
            Invoke-PythonTool 'export_tracearr_backup.py' $export
        } else {
            $TracearrCsv = (Resolve-Path -LiteralPath $TracearrCsv).Path
        }
        $import = @('--jellyfin-data', $Data, '--server-id', $serverId, '--source-csv', $TracearrCsv)
        Invoke-PythonTool 'transfer_tracearr.py' $import
    }

    $rollback = Join-Path $Backups ('before-mediaflow-' + $meta.version + '-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0,8))
    $savedPlugins = Join-Path $rollback 'plugins'
    [void](New-Item -ItemType Directory -Path $savedPlugins -Force)
    $config = Join-Path $configDir 'Mediaflow.Plugin.xml'
    $savedConfig = Join-Path $rollback 'Mediaflow.Plugin.xml'
    $tempConfig = Join-Path $configDir ('.mediaflow-' + [guid]::NewGuid().ToString('N') + '.xml')
    $target = Join-Path $plugins ('Mediaflow_' + $meta.version)
    $placed = $false
    $configChanged = $false
    try {
        Stop-Service -Name 'JellyfinServer'
        (Get-Service -Name 'JellyfinServer').WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
        if (Test-Path -LiteralPath $config -PathType Leaf) { Copy-Item -LiteralPath $config -Destination $savedConfig }
        if ($PluginOnly) {
            Invoke-PythonTool 'transfer_tracearr.py' @('--jellyfin-data', $Data, '--server-id', $serverId, '--backup-only', '--backup-dir', $rollback)
        } else {
            Invoke-PythonTool 'transfer_tracearr.py' ($import + @('--apply', '--backup-dir', $rollback))
        }
        foreach ($old in $oldPackages) { Move-Item -LiteralPath $old.FullName -Destination $savedPlugins }
        [void](New-Item -ItemType Directory -Path $target)
        $placed = $true
        Copy-Item -LiteralPath ($assemblyPaths + $metaPath) -Destination $target
        $licenses = Join-Path $PSScriptRoot 'licenses'
        if (Test-Path -LiteralPath $licenses -PathType Container) {
            Copy-Item -LiteralPath $licenses -Destination $target -Recurse
        }
        foreach ($assembly in $assemblyPaths) {
            $installed = Join-Path $target ([IO.Path]::GetFileName($assembly))
            if ((Get-FileHash -LiteralPath $installed).Hash -ne (Get-FileHash -LiteralPath $assembly).Hash) {
                throw 'An installed DLL does not match the package.'
            }
        }
        if (-not $indexUpdate -or $EnableModelMirror -or $ModelQuotaBytes -gt 0) {
            Set-MediaflowConfiguration $config $tempConfig
            $configChanged = $true
        }
        Start-Service -Name 'JellyfinServer'
        Wait-ForMediaflow $true
    } catch {
        if ($placed -or $configChanged -or @(Get-ChildItem -LiteralPath $savedPlugins -Directory).Count -gt 0) {
            if ((Get-Service -Name 'JellyfinServer').Status -ne 'Stopped') {
                Stop-Service -Name 'JellyfinServer'
                (Get-Service -Name 'JellyfinServer').WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
            }
            if ($placed) { Move-Item -LiteralPath $target -Destination (Join-Path $rollback 'failed-plugin') }
            Get-ChildItem -LiteralPath $savedPlugins -Directory | ForEach-Object {
                Move-Item -LiteralPath $_.FullName -Destination $plugins
            }
            if ($configChanged) {
                if (Test-Path -LiteralPath $savedConfig -PathType Leaf) {
                    Copy-Item -LiteralPath $savedConfig -Destination $config -Force
                } else {
                    Move-Item -LiteralPath $config -Destination (Join-Path $rollback 'failed-config.xml')
                }
            }
        }
        throw
    } finally {
        if (Test-Path -LiteralPath $tempConfig -PathType Leaf) { Remove-Item -LiteralPath $tempConfig -Force }
        if ((Get-Service -Name 'JellyfinServer').Status -eq 'Stopped') { Start-Service -Name 'JellyfinServer' }
    }
    Write-Host ('Installed Mediaflow {0}. Rollback files: {1}' -f $meta.version, $rollback)
    if ($EnableServerIndex) { Write-Host 'Check the Harrier counters in the Mediaflow plugin settings.' }
} finally {
    if ($locked) { $lock.ReleaseMutex() }
    $lock.Dispose()
    if (Test-Path -LiteralPath $work -PathType Container) { Remove-Item -LiteralPath $work -Recurse -Force }
}
