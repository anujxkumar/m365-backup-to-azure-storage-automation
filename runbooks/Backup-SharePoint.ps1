<#
.SYNOPSIS
    Azure Automation runbook (PowerShell 7.2, Hybrid Worker): copies SharePoint document library files to Blob.

.DESCRIPTION
    Same authentication as Backup-Mailboxes.ps1. Enumerates all sites (or those matching
    -SiteUrlFilter), every document library (drive) in each site, and uploads each file to
    <Container>/sharepoint/<yyyy-MM-dd>/<site-host-path>/<library>/<folder path>/<file>
    with the Cool tier. -SinceDays limits to files modified recently (0 = full copy).
    Throws at the end if any file failed.

.PARAMETER SiteUrlFilter
    Wildcard on the site URL, e.g. '*/sites/Finance*'. Default '*'.

.PARAMETER SinceDays
    Only files modified in the last N days. 0 = all. Default 0 (weekly full).

.PARAMETER MaxSites
    Limit for testing. 0 = all.
#>
param(
    [string] $SiteUrlFilter = '*',
    [int] $SinceDays = 0,
    [int] $MaxSites = 0
)

$ErrorActionPreference = 'Stop'
$tenantId  = Get-AutomationVariable -Name TenantId
$clientId  = Get-AutomationVariable -Name ClientId
$vaultName = Get-AutomationVariable -Name KeyVaultName
$certName  = Get-AutomationVariable -Name CertName
$saName    = Get-AutomationVariable -Name StorageAccount
$container = Get-AutomationVariable -Name Container

Connect-AzAccount -Identity | Out-Null
$secret = Get-AzKeyVaultSecret -VaultName $vaultName -Name $certName -AsPlainText
$cert = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
    [Convert]::FromBase64String($secret), [string]::Empty,
    [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet)
$ctx = New-AzStorageContext -StorageAccountName $saName -UseConnectedAccount
Connect-MgGraph -TenantId $tenantId -ClientId $clientId -Certificate $cert -NoWelcome

$runDate = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
$since = if ($SinceDays -gt 0) { (Get-Date).ToUniversalTime().AddDays(-$SinceDays) } else { [datetime]::MinValue }
$tmp = Join-Path $env:TEMP "sp-$runDate"
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
$script:ok = 0; $script:failed = 0

function Get-All([string] $uri) {
    $out = @()
    while ($uri) {
        $page = Invoke-MgGraphRequest -Method GET -Uri $uri -OutputType PSObject
        $out += $page.value
        $uri = $page.'@odata.nextLink'
    }
    $out
}

function Save-Folder($driveId, $itemId, [string] $blobPrefix) {
    $children = Get-All "https://graph.microsoft.com/v1.0/drives/$driveId/items/$itemId/children?`$select=id,name,folder,file,lastModifiedDateTime&`$top=200"
    foreach ($c in $children) {
        if ($c.folder) {
            Save-Folder $driveId $c.id "$blobPrefix/$($c.name)"
        } elseif ($c.file -and ([datetime]$c.lastModifiedDateTime) -ge $since) {
            $local = Join-Path $tmp ([guid]::NewGuid().ToString())
            try {
                Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/drives/$driveId/items/$($c.id)/content" -OutputFilePath $local
                Set-AzStorageBlobContent -File $local -Container $container -Context $ctx -StandardBlobTier Cool -Force `
                    -Blob "$blobPrefix/$($c.name)" | Out-Null
                $script:ok++
            } catch {
                Write-Error "FAIL $blobPrefix/$($c.name): $($_.Exception.Message)" -ErrorAction Continue
                $script:failed++
            } finally { Remove-Item $local -Force -ErrorAction SilentlyContinue }
        }
    }
}

$sites = Get-All 'https://graph.microsoft.com/v1.0/sites/getAllSites?$select=id,webUrl,displayName&$top=200' |
    Where-Object { $_.webUrl -like $SiteUrlFilter -and $_.webUrl -notlike '*-my.sharepoint.com*' }
if ($MaxSites -gt 0) { $sites = $sites | Select-Object -First $MaxSites }

foreach ($s in $sites) {
    $sitePath = ([uri]$s.webUrl).Host + ([uri]$s.webUrl).AbsolutePath.TrimEnd('/')
    try { $drives = Get-All "https://graph.microsoft.com/v1.0/sites/$($s.id)/drives?`$select=id,name,driveType" }
    catch { Write-Output "SKIP site $($s.webUrl): $($_.Exception.Message)"; continue }
    foreach ($d in $drives | Where-Object driveType -eq 'documentLibrary') {
        $root = Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/drives/$($d.id)/root?`$select=id" -OutputType PSObject
        Save-Folder $d.id $root.id "sharepoint/$runDate/$sitePath/$($d.name)"
    }
    Write-Output "Done: $($s.webUrl)"
}

Disconnect-MgGraph | Out-Null
Write-Output "Files uploaded: $($script:ok)  Failed: $($script:failed)"
if ($script:failed -gt 0) { throw "$($script:failed) file(s) failed. See job output." }
