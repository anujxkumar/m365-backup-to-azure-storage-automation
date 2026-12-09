<#
.SYNOPSIS
    Azure Automation runbook (PowerShell 7.2, Hybrid Worker): exports mailbox messages as .eml to Blob.

.DESCRIPTION
    - Reads the app registration certificate from Key Vault with the Automation managed identity.
    - Connects to Microsoft Graph app-only with that certificate.
    - For each user with a mailbox, downloads messages (MIME) received in the last -SinceDays
      days (0 = all) and uploads them to <Container>/mail/<yyyy-MM-dd>/<upn>/<receivedUtc>_<id>.eml
      with the Cool tier.
    - Throws at the end if any upload failed, so the job shows as Failed.

    Automation variables used: TenantId, ClientId, KeyVaultName, CertName, StorageAccount, Container.
    Modules: Az.Accounts, Az.KeyVault, Az.Storage, Microsoft.Graph.Authentication.

.PARAMETER SinceDays
    Only messages received in the last N days. 0 exports everything. Default 1 (nightly).

.PARAMETER MaxUsers
    Limit for testing. 0 = all.
#>
param(
    [int] $SinceDays = 1,
    [int] $MaxUsers = 0
)

$ErrorActionPreference = 'Stop'
$tenantId  = Get-AutomationVariable -Name TenantId
$clientId  = Get-AutomationVariable -Name ClientId
$vaultName = Get-AutomationVariable -Name KeyVaultName
$certName  = Get-AutomationVariable -Name CertName
$saName    = Get-AutomationVariable -Name StorageAccount
$container = Get-AutomationVariable -Name Container

# --- Azure (managed identity) -> certificate and storage context
Connect-AzAccount -Identity | Out-Null
$secret = Get-AzKeyVaultSecret -VaultName $vaultName -Name $certName -AsPlainText
$cert = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
    [Convert]::FromBase64String($secret), [string]::Empty,
    [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet)
$ctx = New-AzStorageContext -StorageAccountName $saName -UseConnectedAccount

# --- Graph (app-only, certificate)
Connect-MgGraph -TenantId $tenantId -ClientId $clientId -Certificate $cert -NoWelcome

$runDate = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
$tmp = Join-Path $env:TEMP "mail-$runDate"
New-Item -ItemType Directory -Path $tmp -Force | Out-Null

function Get-All([string] $uri) {
    $out = @()
    while ($uri) {
        $page = Invoke-MgGraphRequest -Method GET -Uri $uri -OutputType PSObject
        $out += $page.value
        $uri = $page.'@odata.nextLink'
    }
    $out
}

$users = Get-All "https://graph.microsoft.com/v1.0/users?`$select=id,userPrincipalName,mail&`$filter=accountEnabled eq true&`$top=999" |
    Where-Object { $_.mail }
if ($MaxUsers -gt 0) { $users = $users | Select-Object -First $MaxUsers }

$filter = if ($SinceDays -gt 0) { "&`$filter=receivedDateTime ge $((Get-Date).ToUniversalTime().AddDays(-$SinceDays).ToString('yyyy-MM-ddTHH:mm:ssZ'))" } else { '' }
$ok = 0; $failed = 0; $skipped = 0

foreach ($u in $users) {
    try {
        $msgs = Get-All "https://graph.microsoft.com/v1.0/users/$($u.id)/messages?`$select=id,receivedDateTime&`$top=100$filter"
    } catch {
        # users without an Exchange Online mailbox return an error here
        Write-Output "SKIP $($u.userPrincipalName): $($_.Exception.Message.Split([Environment]::NewLine)[0])"
        $skipped++; continue
    }
    foreach ($m in $msgs) {
        $stamp = ([datetime]$m.receivedDateTime).ToUniversalTime().ToString('yyyyMMddTHHmmss')
        $safeId = ($m.id -replace '[^A-Za-z0-9]', '').Substring(0, [Math]::Min(40, ($m.id -replace '[^A-Za-z0-9]', '').Length))
        $file = Join-Path $tmp "$stamp`_$safeId.eml"
        try {
            Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/users/$($u.id)/messages/$($m.id)/`$value" -OutputFilePath $file
            Set-AzStorageBlobContent -File $file -Container $container -Context $ctx -StandardBlobTier Cool -Force `
                -Blob "mail/$runDate/$($u.userPrincipalName)/$(Split-Path $file -Leaf)" | Out-Null
            $ok++
        } catch {
            Write-Error "FAIL $($u.userPrincipalName) $($m.id): $($_.Exception.Message)" -ErrorAction Continue
            $failed++
        } finally {
            Remove-Item $file -Force -ErrorAction SilentlyContinue
        }
    }
    Write-Output "$($u.userPrincipalName): $($msgs.Count) message(s)"
}

Disconnect-MgGraph | Out-Null
Write-Output "Uploaded: $ok  Failed: $failed  Skipped users: $skipped"
if ($failed -gt 0) { throw "$failed message(s) failed to export. See job output." }
