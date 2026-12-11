# Microsoft 365 mailbox and SharePoint export to Azure Storage with Azure Automation (GCC)

> **Use this when:** a Microsoft 365 GCC tenant wants a second copy of Exchange mailboxes and SharePoint files in its own Azure subscription, kept for ~30 days, run on a schedule with no third-party backup product, under a compliance framework (CMMC / NIST 800-171).
> **Platforms:** Microsoft 365 GCC (Moderate), Microsoft Graph (app-only), Azure Automation (runbooks, managed identity, Hybrid Runbook Worker), Azure Key Vault, Azure Blob Storage with lifecycle management · **Effort:** 3–5 days · **Risk:** Low for production data (read-only), Medium for cost and permissions

> [!NOTE]
> **In plain words:** Microsoft keeps your email and files running, but having a second copy that you own is still sensible. This guide builds a scheduled job that copies mailboxes and SharePoint files into your own Azure storage, keeps them for about 30 days and deletes old copies automatically. It also explains when Microsoft's own backup service is the better choice.
>
> **Who it helps:** Microsoft 365 organisations, including government cloud, that need their own backup copy for compliance.  
> **What you end up with:** A scheduled, logged, locked-down backup copy in storage you own.  
> **Real-world size:** 3–5 days.

**At a glance**

```mermaid
flowchart LR
  A["Microsoft 365<br/>mailboxes + SharePoint"] --> B["Azure Automation<br/>runbook schedule"]
  B --> C["Export via<br/>Graph or eDiscovery"]
  C --> D["Azure Storage<br/>in same tenant"]
  D --> E["Retention and<br/>immutability"]
```

## Contents
- [Repository contents](#repository-contents)
- [1. Overview & scope](#1-overview--scope)
- [2. Review / discovery](#2-review--discovery)
- [3. Planning](#3-planning)
- [4. Deployment / configuration](#4-deployment--configuration)
- [5. Validation & testing](#5-validation--testing)
- [6. Rollback](#6-rollback)
- [7. Findings & exceptions](#7-findings--exceptions)
- [8. Lessons learned](#8-lessons-learned)
- [9. Close-out](#9-close-out)
- [References](#references)

## Repository contents
| Path | What it is | Used in |
|---|---|---|
| [`scripts/New-BackupStorage.ps1`](scripts/New-BackupStorage.ps1) | Creates the container, lifecycle rule (tier + delete after N days) and the managed identity's data-plane role | [Phase 1](#phase-1--storage) |
| [`runbooks/Backup-Mailboxes.ps1`](runbooks/Backup-Mailboxes.ps1) | Runbook: exports every mailbox's messages as `.eml` with Graph and uploads them to Blob, one dated folder per run | [Phase 4](#phase-4--runbooks-and-schedules) |
| [`runbooks/Backup-SharePoint.ps1`](runbooks/Backup-SharePoint.ps1) | Runbook: copies every document library file from every site to Blob, keeping the folder structure | [Phase 4](#phase-4--runbooks-and-schedules) |
| [`docs/app-registration-permissions.md`](docs/app-registration-permissions.md) | App registration, Graph application permissions, certificate in Key Vault, and who can read what | [Phase 2](#phase-2--app-registration-and-key-vault) |
| [`docs/restore-procedures.md`](docs/restore-procedures.md) | Finding and restoring a mailbox item or a file from the export | [5. Validation](#5-validation--testing) |

---

## 1. Overview & scope
~~~text
Schedule ─► Automation runbook (Hybrid Worker) ─► Graph (app-only, cert from Key Vault) ─► mail / SharePoint
                                     └─► Blob container  mail/<date>/<user>/…   sharepoint/<date>/<site>/<library>/…
                                                       └─ lifecycle: Cool on upload, delete after 30 days
~~~
| In scope | Out of scope |
|---|---|
| Mailbox messages (all folders), SharePoint document libraries, OneDrive optional, 30-day retention, logging | Teams chats, calendar/contacts fidelity, item-level point-in-time restore UI, PST export |

> **Read first:** Microsoft 365 Backup (the native, pay-as-you-go service) is now available for GCC and gives immutable backups with in-place restore. Offer it as the primary option; this repo is the lightweight "own copy in our own storage" option, or a complement to it.

**End state:** a scheduled, logged export of mail and files into a locked-down storage account the client owns, deleted automatically after the retention period.

---

## 2. Review / discovery
| Item | How |
|---|---|
| Tenant cloud (GCC Moderate vs GCC High) | GCC High uses different Graph/login endpoints; this repo assumes GCC Moderate (`graph.microsoft.com`) |
| Data volume | Microsoft 365 admin center → Reports → Usage → Exchange mailbox usage, SharePoint site usage |
| Which mailboxes (user, shared) and sites are in scope | Client decision; export from the reports |
| Retention and storage tier wanted | Client asked for 30 days in "archive" (see F1) |
| Network rules on the target storage account | Storage → Networking; firewall on or off, private endpoint |
| Existing Automation account, Hybrid Worker, Key Vault | Azure portal |

---

## 3. Planning
| Decision | Choice | Why |
|---|---|---|
| Storage tier | **Cool** on upload, delete after 30 days | Archive has a 180-day minimum (early-deletion charge) and is offline; Cool's minimum is 30 days |
| Auth to Graph | App registration with a **certificate** stored in Key Vault | No secrets in runbooks; certificate rotation is auditable |
| Auth to Storage | Automation account **managed identity** + *Storage Blob Data Contributor* on the container | No storage keys; SAS avoided for compliance |
| Where runbooks run | **Hybrid Runbook Worker** in the VNet | Storage and Key Vault firewalls block the Azure sandbox; Automation is not a trusted service |
| Frequency | Mail nightly, SharePoint weekly (or nightly incremental by `lastModifiedDateTime`) | Volume and throttling |
| Separation | Dedicated storage account, no public access, soft delete on, immutability policy if required | Backup copy can't be altered easily |

---

## 4. Deployment / configuration

### Phase 1 — Storage
```powershell
Connect-AzAccount -Environment AzureCloud
.\scripts\New-BackupStorage.ps1 -ResourceGroup rg-m365backup -StorageAccount stm365backup01 `
    -Container m365-export -RetentionDays 30 -AutomationAccount aa-m365backup
```
The script creates the container, a lifecycle rule that deletes blobs after `RetentionDays` (the runbooks upload straight to Cool, so no tiering rule is needed) and assigns **Storage Blob Data Contributor** on the container to the Automation account's managed identity.

Then on the storage account: disable public blob access, enable blob soft delete (7 days), set the firewall to *selected networks* with the Hybrid Worker's subnet.

### Phase 2 — App registration and Key Vault
Steps and permission list: [`docs/app-registration-permissions.md`](docs/app-registration-permissions.md).
1. Entra → App registrations → new, single tenant.
2. API permissions → Microsoft Graph → **Application**: `Mail.Read`, `User.Read.All`, `Sites.Read.All` (and `Files.Read.All` if OneDrive is in scope) → **Grant admin consent**.
3. Optional: restrict mailbox access to a mail-enabled security group with Exchange RBAC for Applications.
4. Create a certificate in Key Vault, upload its public part to the app registration.
5. Give the Automation managed identity **Key Vault Secrets User** (to read the certificate's secret) on the vault.

### Phase 3 — Automation account
1. Enable the system-assigned managed identity.
2. Add a Hybrid Worker group with a Windows VM in the VNet (extension-based worker), PowerShell 7.2+ installed on it.
3. Import modules (PowerShell 7.2 runtime): `Az.Accounts`, `Az.KeyVault`, `Az.Storage`, `Microsoft.Graph.Authentication`.
4. Variables: `TenantId`, `ClientId`, `KeyVaultName`, `CertName`, `StorageAccount`, `Container`.

### Phase 4 — Runbooks and schedules
1. Import [`runbooks/Backup-Mailboxes.ps1`](runbooks/Backup-Mailboxes.ps1) and [`runbooks/Backup-SharePoint.ps1`](runbooks/Backup-SharePoint.ps1) as PowerShell 7.2 runbooks, publish.
2. **Test pane** with `-MaxUsers 2` / `-MaxSites 1` on the Hybrid Worker group.
3. Link schedules: mail daily 01:00, SharePoint Sunday 02:00, *Run on: Hybrid Worker group*.
4. Alert: Azure Monitor alert on failed Automation jobs (or the runbook's error count in the job output) to the support mailbox.

---

## 5. Validation & testing
| Test | Expected |
|---|---|
| Runbook test with 2 users | Job *Completed*; blobs under `mail/<date>/<user>/…` with `.eml` files that open in Outlook |
| SharePoint test with 1 site | Files present with folder structure, sizes match |
| Blob tier | *Cool* |
| Lifecycle | Rule visible; blobs older than retention disappear the next day |
| Access | A normal user can't list the container; storage has no public access |
| Restore drill | One message and one file restored per [`docs/restore-procedures.md`](docs/restore-procedures.md) |

---

## 6. Rollback
The solution only reads from Microsoft 365. To remove it: unlink schedules, delete runbooks, remove the app registration's consent and certificate, and delete the container (after the client confirms retention is no longer needed).

---

## 7. Findings & exceptions
| # | Finding | Impact | Action |
|---|---|---|---|
| F1 | Client asked for 30-day retention in the **Archive** tier | Archive charges early deletion for anything removed before 180 days, and data is offline until rehydrated (hours) | Used **Cool** with a 30-day delete rule |
| F2 | First runbook version wrote to `C:\Temp` paths and assumed an interactive sign-in | Fails in the Automation sandbox | Rewritten for app-only auth, `$env:TEMP`, and per-item upload |
| F3 | Runbook completed **successfully** but the container stayed empty | A job shows *Completed* when per-item errors are only caught and logged | Runbooks now count failures and throw at the end if any upload failed |
| F4 | `A parameter cannot be found that matches parameter name 'Value'` for some users | The cmdlet available in the runbook runtime didn't match the one the script was written for | Rewritten runbooks call Graph directly with `Invoke-MgGraphRequest`; pin module versions in the runtime environment |
| F5 | Runbook couldn't read the certificate from Key Vault; storage calls blocked | Key Vault and Storage firewalls block the Automation sandbox even with "trusted services" | Moved jobs to the Hybrid Runbook Worker in an allowed subnet |
| F6 | Conditional Access sign-in frequency (8 h) broke unattended `azcopy` sessions on a Linux host | Re-prompts | Use a service principal (certificate) or managed identity for unattended copies; workload identities are evaluated by CA separately |

**Scope note:** Teams chats, calendars and contacts are not exported by these runbooks; agree with the client how those are covered (Microsoft 365 retention policies or Microsoft 365 Backup).

---

## 8. Lessons learned
1. Check the tier's minimum retention before promising "archive". It decides the cost.
2. Make runbooks fail loudly: a green job with no data is worse than a red one.
3. If storage or Key Vault has a firewall, plan a Hybrid Runbook Worker from day one.
4. Mention Microsoft 365 Backup up front; for many tenants it's the simpler answer.

## 9. Close-out
- [ ] App registration ID, permissions and certificate expiry recorded; renewal reminder set
- [ ] Storage account, lifecycle rule and RBAC documented
- [ ] Schedules, alert rule and on-call mailbox documented
- [ ] Restore drill evidence saved (screenshots/log)

## Symptoms and error messages this guide helps with

If you searched for one of these, you're in the right place:

- **Export Microsoft 365 mailboxes and SharePoint files to Azure Blob storage**: Automation runbook design.
- **Microsoft Graph app-only access to mailboxes: limit with an application access policy**: Scoping permissions.
- **Azure Automation Hybrid Worker with a Key Vault certificate**: Authentication setup.
- **Microsoft Graph throttling (HTTP 429) during export**: Retry and batching.

## References
**Microsoft Learn**
- [Microsoft 365 Backup overview (available for GCC)](https://learn.microsoft.com/microsoft-365/backup/backup-overview)
- [Access tiers for blob data (minimum retention, early deletion)](https://learn.microsoft.com/azure/storage/blobs/access-tiers-overview) · [Lifecycle management overview](https://learn.microsoft.com/azure/storage/blobs/lifecycle-management-overview)
- [Runbook execution environments (sandbox vs Hybrid Worker, firewalls)](https://learn.microsoft.com/azure/automation/automation-runbook-execution) · [Extension-based Hybrid Runbook Workers](https://learn.microsoft.com/azure/automation/extension-based-hybrid-runbook-worker-install)
- [Managed identities for Azure Automation](https://learn.microsoft.com/azure/automation/enable-managed-identity-for-automation)
- [Graph: get MIME content of a message](https://learn.microsoft.com/graph/outlook-get-mime-message) · [List driveItem children](https://learn.microsoft.com/graph/api/driveitem-list-children)
- [Limit app access to specific mailboxes (RBAC for Applications)](https://learn.microsoft.com/exchange/permissions-exo/application-rbac)
- [Microsoft Graph national cloud deployments](https://learn.microsoft.com/graph/deployments)
