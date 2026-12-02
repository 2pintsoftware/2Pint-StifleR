<#
.SYNOPSIS
    Keeps CacheR tracks in step with the Active versions of DeployR content items.

.DESCRIPTION
    StifleR creates CacheR tracks for DeployR content one at a time, from the dashboard
    (CacheR > Packages). This script keeps those tracks up to date through the StifleR
    REST API and, with -AddNew, also creates tracks for every Active version of every
    DeployR content item. It can run by hand or as a scheduled task.

    By default the script only updates tracks that already exist. For each run it:
      1. Reads all DeployR content items and their versions through the StifleR server.
      2. Reads all CacheR tracks of type DeployR on the selected CacheR server.
      3. With -AddNew only: creates a track for every Active version that has no track yet.
         Without -AddNew, the number of versions without a track is logged.
      4. Refreshes a track when the content of its version changed. DeployR gives every
         version a content hash. When it differs from the hash the track was created with,
         someone uploaded new content to the existing version, and the script asks StifleR
         to recalculate the track. This is the same as Refresh in the dashboard: CacheR
         keeps serving the old content until the new Content Information is processed.
      5. Retries tracks whose Content Information never arrived
         (status AwaitingContentInformation or ProcessingErrorsWithRetryLimitReached).
      6. Reports stale tracks: tracks for versions that are Deprecated or were deleted, and
         tracks whose content item was deleted. Stale tracks are only removed when you pass
         -RemoveStale.

    Versions with status In Development are skipped: no track is created, refreshed or
    reported as stale for them, and the log states how many were skipped. With
    -IncludeInDevelopment they are handled like Active versions.

    Versions are skipped when they cannot be tracked: content items of type ExternalURL,
    versions without uploaded content, and content smaller than 64 KB.

    Requirements
      - Windows PowerShell 5.1 or later.
      - StifleR server 3.1.2645.1006 or later (the first build that creates CacheR tracks for
        DeployR content), with a DeployR server and a CacheR server connected. The CacheR
        server must be a version that supports DeployR tracks.
      - DeployR Enterprise licence (DeployR only generates Content Information with it).
      - The account that runs the script needs StifleR admin access (it creates and
        deletes tracks) and read access to the DeployR content items.

.PARAMETER StifleRUrl
    Base URL of the StifleR server API, the same address the dashboard uses.
    Default: http://localhost:9000

.PARAMETER CacheRServer
    Name or ID of the CacheR server to manage tracks on. By default the CacheR server
    marked as default in StifleR, or the only one if there is just one.

.PARAMETER CacheRVersion
    CacheR API version sent with each CacheR request. Leave empty unless the StifleR
    setting GeneralSettings.CacheRVersion is set, in which case use the same value.

.PARAMETER AddNew
    Also create tracks for Active versions (and In Development versions, with
    -IncludeInDevelopment) that have no track yet. Without this switch the
    script only refreshes, retries and reports the tracks that already exist.

.PARAMETER IncludeInDevelopment
    Handle versions with status In Development like Active versions: refresh their existing
    tracks and, with -AddNew, create tracks for them. Without this switch they are skipped.

.PARAMETER Priority
    Priority for tracks created with -AddNew: None, Low, Medium or High.
    Default: None (same as the dashboard).

.PARAMETER Name
    Only manage content items whose name matches one of these wildcard patterns.

.PARAMETER ExcludeName
    Skip content items whose name matches one of these wildcard patterns.

.PARAMETER Tag
    Only manage content items that have at least one of these DeployR tags.

.PARAMETER RemoveStale
    Delete stale tracks. Without this switch they are only reported.
    Removal is refused when the DeployR content list could not be read completely.
    -Name, -ExcludeName and -Tag also limit removal, except for tracks whose content item
    no longer exists in DeployR: those are stale whatever the filters.

.PARAMETER Credential
    Account to call the StifleR API with. By default the account running the script.

.PARAMETER LogPath
    Append the run log to this file.

.PARAMETER PassThru
    Return one result object per content version or track, for example to pipe to Export-Csv.

.EXAMPLE
    .\Sync-DeployRCacheTracks.ps1 -StifleRUrl http://stifler01:9000 -WhatIf

    Shows which existing tracks the script would refresh and which are stale, without
    changing anything.

.EXAMPLE
    .\Sync-DeployRCacheTracks.ps1 -StifleRUrl http://stifler01:9000 -LogPath C:\Logs\CacheTrackSync.log

    Refreshes existing tracks whose content changed, and reports stale tracks.

.EXAMPLE
    .\Sync-DeployRCacheTracks.ps1 -StifleRUrl http://stifler01:9000 -AddNew -Priority High -WhatIf

    Shows which tracks -AddNew would create, without changing anything.

.EXAMPLE
    .\Sync-DeployRCacheTracks.ps1 -StifleRUrl http://stifler01:9000 -AddNew -RemoveStale -PassThru | Export-Csv .\sync.csv -NoTypeInformation

    Creates missing tracks, refreshes existing ones, deletes stale tracks, and saves every
    result to a CSV file.

.EXAMPLE
    .\Sync-DeployRCacheTracks.ps1 -StifleRUrl http://stifler01:9000 -AddNew -Tag CacheR -ExcludeName 'Test*'

    Creates and updates tracks only for content items tagged CacheR, except those whose
    name starts with Test.

.NOTES
    Exit code 0 when every action succeeded, 1 when at least one failed or CacheR rejected
    the Content Information of a track.
    Not an official 2Pint Software product feature. Test with -WhatIf first.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$StifleRUrl = 'http://localhost:9000',
    [string]$CacheRServer,
    [string]$CacheRVersion = '',
    [switch]$AddNew,
    [switch]$IncludeInDevelopment,
    [ValidateSet('None', 'Low', 'Medium', 'High')]
    [string]$Priority = 'None',
    [string[]]$Name,
    [string[]]$ExcludeName,
    [string[]]$Tag,
    [switch]$RemoveStale,
    [System.Management.Automation.PSCredential]$Credential,
    [string]$LogPath,
    [switch]$PassThru
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------------------------
# Constants (values of the StifleR enums; the API may return either the number or the name)
# ---------------------------------------------------------------------------------------------
$MinimumContentSize = 64 * 1024          # CacheR does not track content below 64 KB
$PageSize = 100
$MaxPages = 10000
$ContentTypeDeployR = 7
$PriorityValues = @{ None = 0; Low = 1; Medium = 2; High = 3 }
$TrackStatusNames = @{
    0 = 'New'; 5 = 'AwaitingContentInformation'; 10 = 'InCiDownloadProcess'; 20 = 'InHashProcess'
    50 = 'ProcessingErrors'; 60 = 'ProcessingErrorsWithRetryLimitReached'; 100 = 'Processed'
    200 = 'HashRecalculationRequested'; 400 = 'Deleted'
}
$VersionStatusNames = @{ 0 = 'Active'; 1 = 'Deprecated'; 2 = 'In_Development' }
$TrackStatusBusy = @(10, 20, 200)        # CacheR is working on the track: leave it alone
$TrackStatusRetry = @(5, 60)             # Content Information never arrived or retries ran out

# ---------------------------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------------------------
function Write-Log {
    param([string]$Message, [ValidateSet('Info', 'Warning', 'Error')][string]$Level = 'Info')

    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level.ToUpper(), $Message
    switch ($Level) {
        'Warning' { Write-Host $line -ForegroundColor Yellow }
        'Error' { Write-Host $line -ForegroundColor Red }
        default { Write-Host $line }
    }
    if ($LogPath) {
        Add-Content -Path $LogPath -Value $line -Encoding UTF8
    }
}

# Converts an enum value from the API (number or name) to its number, using a number->name map
function ConvertTo-EnumNumber {
    param($Value, [hashtable]$Names)

    if ($null -eq $Value) { return $null }
    $text = [string]$Value
    $number = 0
    if ([int]::TryParse($text, [ref]$number)) { return $number }
    foreach ($key in $Names.Keys) {
        if ($Names[$key] -eq $text) { return [int]$key }
    }
    return $null
}

function Get-EnumName {
    param($Value, [hashtable]$Names)

    $number = ConvertTo-EnumNumber -Value $Value -Names $Names
    if ($null -ne $number -and $Names.ContainsKey($number)) { return $Names[$number] }
    return [string]$Value
}

# HttpStatusCode from the API envelope (number or name) to a number
function ConvertTo-StatusCode {
    param($Value)

    if ($null -eq $Value) { return 0 }
    $number = 0
    if ([int]::TryParse([string]$Value, [ref]$number)) { return $number }
    try { return [int]([System.Net.HttpStatusCode][string]$Value) } catch { return 0 }
}

function ConvertTo-NormalizedId {
    param($Value)

    $guid = [guid]::Empty
    if ([guid]::TryParse([string]$Value, [ref]$guid)) { return $guid.ToString() }
    return ([string]$Value).Trim().ToLowerInvariant()
}

function Get-PropertyValue {
    param($Object, [string]$Property)

    if ($null -eq $Object) { return $null }
    $prop = $Object.PSObject.Properties[$Property]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function Get-QueryString {
    param([hashtable]$Query)

    if (-not $Query -or $Query.Count -eq 0) { return '' }
    $parts = foreach ($key in $Query.Keys) {
        $value = $Query[$key]
        if ($null -eq $value) { continue }
        '{0}={1}' -f [uri]::EscapeDataString($key), [uri]::EscapeDataString([string]$value)
    }
    return '?' + ($parts -join '&')
}

# Calls the StifleR API. Throws with the server's message on an HTTP error.
function Invoke-StifleRApi {
    param(
        [ValidateSet('Get', 'Post', 'Delete')][string]$Method = 'Get',
        [string]$Path,
        [hashtable]$Query,
        $Body,
        [int]$TimeoutSec = 120
    )

    $uri = '{0}/api/{1}{2}' -f $StifleRUrl.TrimEnd('/'), $Path, (Get-QueryString -Query $Query)
    $params = @{
        Uri        = $uri
        Method     = $Method
        TimeoutSec = $TimeoutSec
        Headers    = @{ Accept = 'application/json' }
    }
    if ($Credential) { $params.Credential = $Credential } else { $params.UseDefaultCredentials = $true }
    if ($null -ne $Body) {
        # Send UTF-8 bytes: Windows PowerShell 5.1 would otherwise encode non-ASCII names wrongly
        $json = $Body | ConvertTo-Json -Depth 10 -Compress
        $params.Body = [System.Text.Encoding]::UTF8.GetBytes($json)
        $params.ContentType = 'application/json; charset=utf-8'
    }

    try {
        return Invoke-RestMethod @params
    }
    catch {
        $status = ''
        $response = Get-PropertyValue -Object $_.Exception -Property 'Response'
        if ($response) { $status = '{0} ' -f [int]$response.StatusCode }
        $detail = $_.Exception.Message
        $bodyText = $null
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) {
            $bodyText = $_.ErrorDetails.Message
        }
        elseif ($response) {
            # Windows PowerShell 5.1 does not always fill ErrorDetails: read the body ourselves
            try {
                $stream = $response.GetResponseStream()
                if ($stream.CanSeek) { $stream.Position = 0 }
                $reader = New-Object System.IO.StreamReader($stream)
                $bodyText = $reader.ReadToEnd()
                $reader.Dispose()
            }
            catch { }
        }
        if ($bodyText) {
            $detail = $bodyText
            try {
                $errorBody = $bodyText | ConvertFrom-Json
                foreach ($field in 'message', 'responseMessage', 'Message') {
                    $text = Get-PropertyValue -Object $errorBody -Property $field
                    if ($text) { $detail = $text; break }
                }
            }
            catch { }
        }
        throw ('{0} {1} failed: {2}{3}' -f $Method.ToUpper(), $uri, $status, $detail)
    }
}

# The CacheR endpoints answer HTTP 200 with an envelope { responseCode, responseMessage, result }.
function Invoke-CacheRApi {
    param(
        [ValidateSet('Get', 'Post', 'Delete')][string]$Method = 'Get',
        [string]$Path,
        [hashtable]$Query,
        $Body,
        [int]$TimeoutSec = 120
    )

    $envelope = Invoke-StifleRApi -Method $Method -Path $Path -Query $Query -Body $Body -TimeoutSec $TimeoutSec
    $code = ConvertTo-StatusCode (Get-PropertyValue -Object $envelope -Property 'responseCode')
    [pscustomobject]@{
        Code    = $code
        Success = ($code -ge 200 -and $code -lt 300)
        Message = [string](Get-PropertyValue -Object $envelope -Property 'responseMessage')
        Result  = Get-PropertyValue -Object $envelope -Property 'result'
    }
}

# Reads every page of a DeployR list endpoint. DeployR pages by page index (lastValue) and
# returns nextPageToken until the last page.
function Get-DeployRPagedList {
    param([string]$Path)

    $all = New-Object System.Collections.Generic.List[object]
    $seen = @{}
    $lastValue = 0
    for ($page = 0; $page -lt $MaxPages; $page++) {
        $result = Invoke-StifleRApi -Path $Path -Query @{ PageSize = $PageSize; LastValue = $lastValue; Ascending = 'true' }
        $values = @(Get-PropertyValue -Object $result -Property 'values')
        $added = 0
        foreach ($value in $values) {
            if ($null -eq $value) { continue }
            $id = [string](Get-PropertyValue -Object $value -Property 'id')
            if ($id -and $seen.ContainsKey($id)) { continue }
            if ($id) { $seen[$id] = $true }
            $all.Add($value)
            $added++
        }

        $token = [string](Get-PropertyValue -Object $result -Property 'nextPageToken')
        $total = [int](Get-PropertyValue -Object $result -Property 'totalRecords')
        if (-not $token -or $added -eq 0 -or ($total -gt 0 -and $all.Count -ge $total)) { break }

        if ($token -match '(?i)lastValue=(\d+)') { $lastValue = [int]$Matches[1] } else { $lastValue++ }
    }
    return , $all.ToArray()
}

function Test-NameMatch {
    param([string]$Text, [string[]]$Patterns)

    foreach ($pattern in $Patterns) {
        if ($Text -like $pattern) { return $true }
    }
    return $false
}

function Test-InScope {
    param($Item)

    $itemName = [string](Get-PropertyValue -Object $Item -Property 'name')
    if ($Name -and -not (Test-NameMatch -Text $itemName -Patterns $Name)) { return $false }
    if ($ExcludeName -and (Test-NameMatch -Text $itemName -Patterns $ExcludeName)) { return $false }
    if ($Tag) {
        $itemTags = @(@(Get-PropertyValue -Object $Item -Property 'tags') | Where-Object { $_ })
        $hit = $false
        foreach ($t in $itemTags) {
            if ($Tag -contains [string]$t) { $hit = $true; break }
        }
        if (-not $hit) { return $false }
    }
    return $true
}

$results = New-Object System.Collections.Generic.List[object]

function Add-Result {
    param(
        [string]$Action,
        [string]$Outcome,
        [string]$ContentItem,
        [string]$ContentItemId,
        $Version,
        [string]$TrackId,
        [string]$Detail
    )

    $results.Add([pscustomobject]@{
            Action        = $Action
            Outcome       = $Outcome
            ContentItem   = $ContentItem
            Version       = $Version
            TrackId       = $TrackId
            Detail        = $Detail
            ContentItemId = $ContentItemId
        })
}

# ---------------------------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------------------------
try {
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
}
catch { }

Write-Log "Sync of DeployR content to CacheR tracks started on $StifleRUrl$(if ($WhatIfPreference) { ' (WhatIf: nothing is changed)' })"

try {
    # --- CacheR server ---------------------------------------------------------------------------
    $servers = Invoke-CacheRApi -Path 'cacher-server'
    if (-not $servers.Success) { throw "Could not list the CacheR servers: $($servers.Code) $($servers.Message)" }
    $serverList = @(@($servers.Result) | Where-Object { $_ })
    if ($serverList.Count -eq 0) { throw 'No CacheR server is connected to StifleR.' }

    if ($CacheRServer) {
        $target = $serverList | Where-Object {
            (ConvertTo-NormalizedId $_.id) -eq (ConvertTo-NormalizedId $CacheRServer) -or
            [string](Get-PropertyValue -Object $_ -Property 'serviceName') -eq $CacheRServer
        } | Select-Object -First 1
        if (-not $target) {
            $names = ($serverList | ForEach-Object { '{0} ({1})' -f (Get-PropertyValue -Object $_ -Property 'serviceName'), $_.id }) -join ', '
            throw "CacheR server '$CacheRServer' was not found. Connected CacheR servers: $names"
        }
    }
    else {
        $target = $serverList | Where-Object { (Get-PropertyValue -Object $_ -Property 'isDefault') -eq $true } | Select-Object -First 1
        if (-not $target -and $serverList.Count -eq 1) { $target = $serverList[0] }
        if (-not $target) {
            $names = ($serverList | ForEach-Object { '{0} ({1})' -f (Get-PropertyValue -Object $_ -Property 'serviceName'), $_.id }) -join ', '
            throw "Several CacheR servers are connected and none is the default. Use -CacheRServer with one of: $names"
        }
    }
    $targetId = [string]$target.id
    $targetName = [string](Get-PropertyValue -Object $target -Property 'serviceName')
    if (-not $targetName) { $targetName = $targetId }
    Write-Log "CacheR server: $targetName ($targetId)"
    $cacheRQuery = @{ Target = $targetId; CacheRVersion = $CacheRVersion }

    # --- DeployR inventory -----------------------------------------------------------------------
    $items = Get-DeployRPagedList -Path 'content-items'
    Write-Log "DeployR content items: $($items.Count)"

    $inventoryComplete = $true
    $itemsById = @{}          # normalized item id -> item
    $versionsByItem = @{}     # normalized item id -> list of versions (only for items in scope)
    foreach ($item in $items) {
        $itemId = ConvertTo-NormalizedId $item.id
        $itemsById[$itemId] = $item
        if (-not (Test-InScope -Item $item)) { continue }
        if ((Get-EnumName -Value $item.contentItemType -Names @{ 0 = 'SingleFile'; 1 = 'Folder'; 2 = 'ExternalURL' }) -eq 'ExternalURL') {
            $versionsByItem[$itemId] = @()
            continue
        }
        try {
            $versionsByItem[$itemId] = Get-DeployRPagedList -Path ('content-items/{0}/Versions' -f $item.id)
        }
        catch {
            $inventoryComplete = $false
            Write-Log "Could not read the versions of '$($item.name)': $($_.Exception.Message)" -Level Warning
            Add-Result -Action 'ReadVersions' -Outcome 'Failed' -ContentItem $item.name -ContentItemId $item.id -Detail $_.Exception.Message
        }
    }

    # --- Existing DeployR tracks ------------------------------------------------------------------
    $tracks = New-Object System.Collections.Generic.List[object]
    $pageNumber = 1
    while ($pageNumber -le $MaxPages) {
        $query = $cacheRQuery.Clone()
        $query.PageNumber = $pageNumber
        $query.PageSize = 200
        $list = Invoke-CacheRApi -Path 'cache-tracks' -Query $query
        if (-not $list.Success) { throw "Could not list the CacheR tracks: $($list.Code) $($list.Message)" }
        $pageTracks = @(@(Get-PropertyValue -Object $list.Result -Property 'results') | Where-Object { $_ })
        $totalCount = [int](Get-PropertyValue -Object $list.Result -Property 'totalCount')
        foreach ($track in $pageTracks) { $tracks.Add($track) }
        if ($pageTracks.Count -eq 0 -or $tracks.Count -ge $totalCount) { break }
        $pageNumber++
    }

    $deployRTracks = @($tracks | Where-Object {
            (ConvertTo-EnumNumber -Value $_.contentType -Names @{ 7 = 'DeployR' }) -eq $ContentTypeDeployR -and
            (ConvertTo-EnumNumber -Value $_.status -Names $TrackStatusNames) -ne 400
        })
    Write-Log "CacheR tracks: $($tracks.Count), of which DeployR: $($deployRTracks.Count)"

    $tracksByKey = @{}        # "itemId|version" -> track
    foreach ($track in $deployRTracks) {
        $key = '{0}|{1}' -f (ConvertTo-NormalizedId $track.contentId), [int]$track.version
        if (-not $tracksByKey.ContainsKey($key)) { $tracksByKey[$key] = $track }
    }

    # Approved DeployR servers in StifleR. A refresh fetches the new Content Information from the
    # DeployR server stored on the track (sourceServerId); when StifleR no longer knows that server
    # the refresh fails after CacheR has already reset the track, so such tracks are not refreshed.
    $deployRServers = $null
    try {
        $deployRList = Invoke-StifleRApi -Path 'infrastructureService/type/11'
        $deployRServers = @{}
        foreach ($server in @($deployRList)) {
            if ($server) { $deployRServers[(ConvertTo-NormalizedId $server.id)] = $server }
        }
        $deployRNames = ($deployRServers.Values | ForEach-Object {
                $serverName = Get-PropertyValue -Object $_ -Property 'friendlyName'
                if (-not $serverName) { $serverName = Get-PropertyValue -Object $_ -Property 'serviceName' }
                '{0} ({1})' -f $serverName, $_.id
            }) -join ', '
        if (-not $deployRNames) { $deployRNames = 'none' }
        Write-Log "Approved DeployR servers in StifleR: $deployRNames"
    }
    catch {
        Write-Log "Could not list the DeployR servers, the source server of tracks is not checked: $($_.Exception.Message)" -Level Warning
    }

    # DeployR servers the known content items come from (tracks of other DeployR servers are not ours)
    $knownSourceServers = @{}
    foreach ($track in $deployRTracks) {
        $sourceServer = Get-PropertyValue -Object $track -Property 'sourceServerId'
        if ($sourceServer -and $itemsById.ContainsKey((ConvertTo-NormalizedId $track.contentId))) {
            $knownSourceServers[(ConvertTo-NormalizedId $sourceServer)] = $true
        }
    }

    # --- Create, refresh and retry ----------------------------------------------------------------
    $wantedKeys = @{}
    $stopCreates = $null
    foreach ($itemId in $versionsByItem.Keys) {
        $item = $itemsById[$itemId]
        $itemName = [string]$item.name
        $isExternal = (Get-EnumName -Value $item.contentItemType -Names @{ 0 = 'SingleFile'; 1 = 'Folder'; 2 = 'ExternalURL' }) -eq 'ExternalURL'
        if ($isExternal) {
            Add-Result -Action 'Skip' -Outcome 'NotTrackable' -ContentItem $itemName -ContentItemId $item.id -Detail 'ExternalURL content items have no content to track'
            continue
        }

        foreach ($version in $versionsByItem[$itemId]) {
            $versionNo = [int]$version.versionNo
            $statusName = Get-EnumName -Value $version.status -Names $VersionStatusNames
            $key = '{0}|{1}' -f $itemId, $versionNo
            if ($statusName -eq 'In_Development') {
                if (-not $IncludeInDevelopment) {
                    # Not created, refreshed or reported as stale: only counted in the log
                    $existing = $null
                    if ($tracksByKey.ContainsKey($key)) { $existing = [string]$tracksByKey[$key].referenceCode }
                    Add-Result -Action 'Skip' -Outcome 'InDevelopment' -ContentItem $itemName -ContentItemId $item.id -Version $versionNo -TrackId $existing -Detail 'Version status is In Development. Run with -IncludeInDevelopment to include it'
                    continue
                }
            }
            elseif ($statusName -ne 'Active') { continue }

            $wantedKeys[$key] = $true

            $hash = [string](Get-PropertyValue -Object $version -Property 'hash')
            $relativePath = [string](Get-PropertyValue -Object $version -Property 'relativePath')
            $contentSize = [long](Get-PropertyValue -Object $version -Property 'contentSize')
            if (-not $hash -or -not $relativePath) {
                # The list may leave out details: read the version itself
                try {
                    $full = Invoke-StifleRApi -Path ('content-items/{0}/Versions/{1}' -f $item.id, $versionNo)
                    $hash = [string](Get-PropertyValue -Object $full -Property 'hash')
                    $relativePath = [string](Get-PropertyValue -Object $full -Property 'relativePath')
                    $contentSize = [long](Get-PropertyValue -Object $full -Property 'contentSize')
                }
                catch {
                    Write-Log "Could not read version $versionNo of '$itemName': $($_.Exception.Message)" -Level Warning
                }
            }

            $track = $null
            if ($tracksByKey.ContainsKey($key)) { $track = $tracksByKey[$key] }

            if (-not $track) {
                if (-not $relativePath) {
                    Add-Result -Action 'Skip' -Outcome 'NotTrackable' -ContentItem $itemName -ContentItemId $item.id -Version $versionNo -Detail 'The version has no uploaded content'
                    continue
                }
                if ($contentSize -lt $MinimumContentSize) {
                    Add-Result -Action 'Skip' -Outcome 'NotTrackable' -ContentItem $itemName -ContentItemId $item.id -Version $versionNo -Detail "Content is $contentSize bytes; CacheR does not track content below 64 KB"
                    continue
                }
                if (-not $AddNew) {
                    Add-Result -Action 'Create' -Outcome 'NotTracked' -ContentItem $itemName -ContentItemId $item.id -Version $versionNo -Detail 'Version without a track. Run with -AddNew to create it'
                    continue
                }
                if ($stopCreates) {
                    Add-Result -Action 'Create' -Outcome 'NotAttempted' -ContentItem $itemName -ContentItemId $item.id -Version $versionNo -Detail $stopCreates
                    continue
                }
                if (-not $PSCmdlet.ShouldProcess("$itemName v$versionNo", 'Create CacheR track')) {
                    Add-Result -Action 'Create' -Outcome 'WhatIf' -ContentItem $itemName -ContentItemId $item.id -Version $versionNo
                    continue
                }

                $body = @{
                    target        = $targetId
                    cacheRVersion = $CacheRVersion
                    contentType   = $ContentTypeDeployR
                    priority      = $PriorityValues[$Priority]
                    contentId     = [string]$item.id
                    version       = $versionNo
                    name          = ''      # StifleR names it "<content item> v<version>"
                    description   = 'Created by Sync-DeployRCacheTracks.ps1'
                    userName      = [string]$env:USERNAME
                    contentOwner  = ''
                }
                try {
                    # StifleR streams the Content Information from DeployR to CacheR in this call
                    $created = Invoke-CacheRApi -Method Post -Path 'cache-tracks' -Body $body -TimeoutSec 600
                    if ($created.Success) {
                        $trackId = [string](Get-PropertyValue -Object $created.Result -Property 'referenceCode')
                        $ciStatus = [string](Get-PropertyValue -Object $created.Result -Property 'contentInformationStatus')
                        $message = [string](Get-PropertyValue -Object $created.Result -Property 'message')
                        $outcome = 'Created'
                        if ($ciStatus -and $ciStatus -ne 'Uploaded') { $outcome = "Created, Content Information $ciStatus" }
                        Add-Result -Action 'Create' -Outcome $outcome -ContentItem $itemName -ContentItemId $item.id -Version $versionNo -TrackId $trackId -Detail $message
                        Write-Log "Created track $trackId for '$itemName' v$versionNo ($outcome)"
                    }
                    elseif ($created.Code -eq 409) {
                        Add-Result -Action 'Create' -Outcome 'AlreadyExists' -ContentItem $itemName -ContentItemId $item.id -Version $versionNo -Detail $created.Message
                    }
                    else {
                        Add-Result -Action 'Create' -Outcome 'Failed' -ContentItem $itemName -ContentItemId $item.id -Version $versionNo -Detail "$($created.Code) $($created.Message)"
                        Write-Log "Could not create a track for '$itemName' v${versionNo}: $($created.Code) $($created.Message)" -Level Error
                        # Errors that will repeat for every item: stop creating
                        if ($created.Message -match 'Enterprise' -or $created.Code -in 502, 503) {
                            $stopCreates = "Not attempted after an earlier error: $($created.Message)"
                        }
                    }
                }
                catch {
                    Add-Result -Action 'Create' -Outcome 'Failed' -ContentItem $itemName -ContentItemId $item.id -Version $versionNo -Detail $_.Exception.Message
                    Write-Log "Could not create a track for '$itemName' v${versionNo}: $($_.Exception.Message)" -Level Error
                }
                continue
            }

            # A track exists: check whether it needs a refresh
            $trackId = [string]$track.referenceCode
            $trackStatus = ConvertTo-EnumNumber -Value $track.status -Names $TrackStatusNames
            $trackStatusName = Get-EnumName -Value $track.status -Names $TrackStatusNames
            $trackHash = [string](Get-PropertyValue -Object $track -Property 'sourceContentHash')

            $reason = $null
            if ($TrackStatusBusy -contains $trackStatus) {
                Add-Result -Action 'None' -Outcome 'InProgress' -ContentItem $itemName -ContentItemId $item.id -Version $versionNo -TrackId $trackId -Detail "Track status $trackStatusName"
                continue
            }
            if ($hash -and $trackHash -and $hash -ne $trackHash) {
                $reason = 'Content of the version changed in DeployR'
            }
            elseif ($TrackStatusRetry -contains $trackStatus) {
                $reason = "Track status $trackStatusName"
            }

            if (-not $reason) {
                $detail = "Track status $trackStatusName"
                if (-not $trackHash) { $detail += '; the track has no source hash, so content changes cannot be detected' }
                elseif (-not $hash) { $detail += '; DeployR returned no hash for the version, so content changes cannot be detected' }
                Add-Result -Action 'None' -Outcome 'UpToDate' -ContentItem $itemName -ContentItemId $item.id -Version $versionNo -TrackId $trackId -Detail $detail
                continue
            }

            $trackSource = [string](Get-PropertyValue -Object $track -Property 'sourceServerId')
            if ($null -ne $deployRServers -and (-not $trackSource -or -not $deployRServers.ContainsKey((ConvertTo-NormalizedId $trackSource)))) {
                $sourceText = $trackSource
                if (-not $sourceText) { $sourceText = '(none)' }
                $detail = "$reason, but the track was created from DeployR server $sourceText, which is not an approved DeployR server in StifleR " +
                    "(approved: $deployRNames). StifleR cannot fetch the new content for this track, so it was not refreshed. " +
                    'Delete the track in the dashboard and run the script with -AddNew to create it again.'
                Add-Result -Action 'Refresh' -Outcome 'SourceServerUnknown' -ContentItem $itemName -ContentItemId $item.id -Version $versionNo -TrackId $trackId -Detail $detail
                Write-Log "Not refreshing track $trackId for '$itemName' v${versionNo}: its DeployR server $sourceText is not known to StifleR" -Level Warning
                continue
            }

            if (-not $PSCmdlet.ShouldProcess("$itemName v$versionNo (track $trackId)", "Refresh CacheR track: $reason")) {
                Add-Result -Action 'Refresh' -Outcome 'WhatIf' -ContentItem $itemName -ContentItemId $item.id -Version $versionNo -TrackId $trackId -Detail $reason
                continue
            }
            try {
                $refresh = Invoke-CacheRApi -Method Post -Path ('cache-tracks/{0}/recalculateHashes' -f $trackId) -Body @{ target = $targetId; cacheRVersion = $CacheRVersion } -TimeoutSec 600
                if ($refresh.Success) {
                    $ciStatus = [string]$refresh.Result
                    $outcome = 'Refreshed'
                    if ($ciStatus -and $ciStatus -ne 'Uploaded') { $outcome = "Refreshed, Content Information $ciStatus" }
                    Add-Result -Action 'Refresh' -Outcome $outcome -ContentItem $itemName -ContentItemId $item.id -Version $versionNo -TrackId $trackId -Detail ('{0}. {1}' -f $reason, $refresh.Message)
                    Write-Log "Refreshed track $trackId for '$itemName' v$versionNo ($reason; $outcome)"
                }
                else {
                    Add-Result -Action 'Refresh' -Outcome 'Failed' -ContentItem $itemName -ContentItemId $item.id -Version $versionNo -TrackId $trackId -Detail "$reason. $($refresh.Code) $($refresh.Message)"
                    Write-Log "Could not refresh track $trackId for '$itemName' v${versionNo}: $($refresh.Code) $($refresh.Message)" -Level Error
                }
            }
            catch {
                Add-Result -Action 'Refresh' -Outcome 'Failed' -ContentItem $itemName -ContentItemId $item.id -Version $versionNo -TrackId $trackId -Detail "$reason. $($_.Exception.Message)"
                Write-Log "Could not refresh track $trackId for '$itemName' v${versionNo}: $($_.Exception.Message)" -Level Error
            }
        }
    }

    # --- Stale tracks --------------------------------------------------------------------------------
    $removalBlocked = $null
    if ($items.Count -eq 0) { $removalBlocked = 'DeployR returned no content items' }
    elseif (-not $inventoryComplete) { $removalBlocked = 'the versions of some content items could not be read' }

    foreach ($track in $deployRTracks) {
        $itemId = ConvertTo-NormalizedId $track.contentId
        $versionNo = [int]$track.version
        $trackId = [string]$track.referenceCode
        $trackName = [string](Get-PropertyValue -Object $track -Property 'name')
        $key = '{0}|{1}' -f $itemId, $versionNo
        if ($wantedKeys.ContainsKey($key)) { continue }

        $reason = $null
        if (-not $itemsById.ContainsKey($itemId)) {
            $sourceServer = Get-PropertyValue -Object $track -Property 'sourceServerId'
            $otherServer = $false
            if ($sourceServer -and $null -ne $deployRServers -and $deployRServers.Count -gt 0) {
                $otherServer = -not $deployRServers.ContainsKey((ConvertTo-NormalizedId $sourceServer))
            }
            elseif ($sourceServer -and $knownSourceServers.Count -gt 0) {
                $otherServer = -not $knownSourceServers.ContainsKey((ConvertTo-NormalizedId $sourceServer))
            }
            if ($otherServer) {
                Add-Result -Action 'None' -Outcome 'OtherDeployRServer' -ContentItem $trackName -ContentItemId $track.contentId -Version $versionNo -TrackId $trackId -Detail "The track's content comes from DeployR server $sourceServer, not the one StifleR uses now; left alone"
                continue
            }
            $reason = 'The content item no longer exists in DeployR'
        }
        else {
            if (-not $versionsByItem.ContainsKey($itemId)) { continue }   # Out of scope (-Name, -ExcludeName, -Tag) or versions unreadable
            $item = $itemsById[$itemId]
            $trackName = [string]$item.name
            $version = $versionsByItem[$itemId] | Where-Object { [int]$_.versionNo -eq $versionNo } | Select-Object -First 1
            if (-not $version) { $reason = "Version $versionNo no longer exists in DeployR" }
            elseif ((Get-EnumName -Value $version.status -Names $VersionStatusNames) -eq 'Deprecated') { $reason = 'Version status is Deprecated' }
            else { continue }   # In Development (skipped above) or any other status: not stale
        }

        if (-not $RemoveStale) {
            Add-Result -Action 'Stale' -Outcome 'Reported' -ContentItem $trackName -ContentItemId $track.contentId -Version $versionNo -TrackId $trackId -Detail "$reason. Run with -RemoveStale to delete the track"
            continue
        }
        if ($removalBlocked) {
            Add-Result -Action 'Remove' -Outcome 'NotAttempted' -ContentItem $trackName -ContentItemId $track.contentId -Version $versionNo -TrackId $trackId -Detail "$reason. Not removed because $removalBlocked"
            continue
        }
        if (-not $PSCmdlet.ShouldProcess("$trackName v$versionNo (track $trackId)", "Delete CacheR track: $reason")) {
            Add-Result -Action 'Remove' -Outcome 'WhatIf' -ContentItem $trackName -ContentItemId $track.contentId -Version $versionNo -TrackId $trackId -Detail $reason
            continue
        }
        try {
            $deleted = Invoke-CacheRApi -Method Delete -Path ('cache-tracks/{0}' -f $trackId) -Query $cacheRQuery
            if ($deleted.Success) {
                Add-Result -Action 'Remove' -Outcome 'Removed' -ContentItem $trackName -ContentItemId $track.contentId -Version $versionNo -TrackId $trackId -Detail $reason
                Write-Log "Removed track $trackId for '$trackName' v$versionNo ($reason)"
            }
            else {
                Add-Result -Action 'Remove' -Outcome 'Failed' -ContentItem $trackName -ContentItemId $track.contentId -Version $versionNo -TrackId $trackId -Detail "$reason. $($deleted.Code) $($deleted.Message)"
                Write-Log "Could not remove track ${trackId}: $($deleted.Code) $($deleted.Message)" -Level Error
            }
        }
        catch {
            Add-Result -Action 'Remove' -Outcome 'Failed' -ContentItem $trackName -ContentItemId $track.contentId -Version $versionNo -TrackId $trackId -Detail "$reason. $($_.Exception.Message)"
            Write-Log "Could not remove track ${trackId}: $($_.Exception.Message)" -Level Error
        }
    }
    if ($RemoveStale -and $removalBlocked) {
        Write-Log "Stale tracks were not removed because $removalBlocked." -Level Warning
    }
    $notTracked = @($results | Where-Object { $_.Outcome -eq 'NotTracked' }).Count
    if ($notTracked -gt 0) {
        Write-Log "$notTracked DeployR version(s) have no CacheR track. Run with -AddNew to create them (add -WhatIf to list them first)."
    }
    $inDevelopment = @($results | Where-Object { $_.Outcome -eq 'InDevelopment' })
    if ($inDevelopment.Count -gt 0) {
        $withTrack = @($inDevelopment | Where-Object { $_.TrackId }).Count
        Write-Log ("Skipped {0} version(s) with status 'In Development' ({1} with an existing track). Run with -IncludeInDevelopment to include them." -f $inDevelopment.Count, $withTrack)
    }
}
catch {
    Write-Log $_.Exception.Message -Level Error
    Add-Result -Action 'Run' -Outcome 'Failed' -Detail $_.Exception.Message
}

# ---------------------------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------------------------
$interesting = @($results | Where-Object { $_.Outcome -ne 'UpToDate' -and $_.Outcome -ne 'NotTrackable' -and $_.Outcome -ne 'InProgress' -and $_.Outcome -ne 'NotTracked' -and $_.Outcome -ne 'InDevelopment' })
if ($interesting.Count -gt 0) {
    $table = $interesting | Sort-Object Action, ContentItem, Version |
        Format-Table Action, Outcome, ContentItem, Version, TrackId, Detail -AutoSize -Wrap | Out-String -Width 220
    Write-Host $table
    if ($LogPath) { Add-Content -Path $LogPath -Value $table -Encoding UTF8 }
}

$summary = ($results | Group-Object Action, Outcome | Sort-Object Name | ForEach-Object { '{0}: {1}' -f $_.Name, $_.Count }) -join '; '
if (-not $summary) { $summary = 'nothing to do' }
Write-Log "Finished. $summary"

$failed = @($results | Where-Object { $_.Outcome -eq 'Failed' -or $_.Outcome -eq 'SourceServerUnknown' -or $_.Outcome -like '*Rejected' }).Count
if ($PassThru) { $results }
if ($failed -gt 0) { exit 1 }
exit 0
