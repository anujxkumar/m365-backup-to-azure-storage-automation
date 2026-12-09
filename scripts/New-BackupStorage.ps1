<#
.SYNOPSIS
    Prepares a blob container for the Microsoft 365 export: container, delete-after-N-days rule,
    and data-plane access for the Automation account's managed identity.

.DESCRIPTION
    Uses an existing StorageV2 account. Runbooks upload blobs with the Cool tier, so the
    lifecycle rule only needs to delete base blobs after RetentionDays (and old versions/snapshots
    if versioning is on).

.EXAMPLE
    Connect-AzAccount
    .\New-BackupStorage.ps1 -ResourceGroup rg-m365backup -StorageAccount stm365backup01 -Container m365-export -RetentionDays 30 -AutomationAccount aa-m365backup
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string] $ResourceGroup,
    [Parameter(Mandatory)] [string] $StorageAccount,
    [Parameter(Mandatory)] [string] $Container,
    [int] $RetentionDays = 30,
    [Parameter(Mandatory)] [string] $AutomationAccount
)

$sa = Get-AzStorageAccount -ResourceGroupName $ResourceGroup -Name $StorageAccount
$ctx = New-AzStorageContext -StorageAccountName $StorageAccount -UseConnectedAccount

if (-not (Get-AzStorageContainer -Name $Container -Context $ctx -ErrorAction SilentlyContinue)) {
    if ($PSCmdlet.ShouldProcess($Container, 'Create container')) {
        New-AzStorageContainer -Name $Container -Context $ctx -Permission Off | Out-Null
        "Created container $Container"
    }
}

# Lifecycle: delete exported blobs after RetentionDays
$filter = New-AzStorageAccountManagementPolicyFilter -PrefixMatch "$Container/" -BlobType blockBlob
$action = Add-AzStorageAccountManagementPolicyAction -BaseBlobAction Delete -DaysAfterModificationGreaterThan $RetentionDays
$action = Add-AzStorageAccountManagementPolicyAction -InputObject $action -SnapshotAction Delete -DaysAfterCreationGreaterThan $RetentionDays
$rule = New-AzStorageAccountManagementPolicyRule -Name "delete-$Container-after-$RetentionDays-days" -Action $action -Filter $filter

if ($PSCmdlet.ShouldProcess($StorageAccount, "Set lifecycle rule ($RetentionDays days)")) {
    # keep any existing rules for other prefixes
    $existing = (Get-AzStorageAccountManagementPolicy -ResourceGroupName $ResourceGroup -StorageAccountName $StorageAccount -ErrorAction SilentlyContinue).Policy.Rules |
        Where-Object Name -ne $rule.Name
    Set-AzStorageAccountManagementPolicy -ResourceGroupName $ResourceGroup -StorageAccountName $StorageAccount -Rule (@($existing) + $rule | Where-Object { $_ }) | Out-Null
    "Lifecycle rule set: delete after $RetentionDays days"
}

# RBAC for the Automation managed identity on the container only
$aa = Get-AzAutomationAccount -ResourceGroupName $ResourceGroup -Name $AutomationAccount -ErrorAction SilentlyContinue
if (-not $aa) { $aa = Get-AzResource -ResourceType Microsoft.Automation/automationAccounts -Name $AutomationAccount | ForEach-Object { Get-AzAutomationAccount -ResourceGroupName $_.ResourceGroupName -Name $_.Name } }
$principalId = $aa.Identity.PrincipalId
if (-not $principalId) { throw "Enable the system-assigned managed identity on $AutomationAccount first." }

$scope = "$($sa.Id)/blobServices/default/containers/$Container"
if (-not (Get-AzRoleAssignment -ObjectId $principalId -Scope $scope -RoleDefinitionName 'Storage Blob Data Contributor' -ErrorAction SilentlyContinue)) {
    if ($PSCmdlet.ShouldProcess($scope, 'Assign Storage Blob Data Contributor to Automation MI')) {
        New-AzRoleAssignment -ObjectId $principalId -Scope $scope -RoleDefinitionName 'Storage Blob Data Contributor' | Out-Null
        'Role assigned (can take a few minutes to apply)'
    }
}

'Next: disable public blob access, enable soft delete, restrict the firewall to the Hybrid Worker subnet.'
