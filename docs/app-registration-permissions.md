# App registration and permissions

## Graph application permissions (admin consent required)
| Permission | Why |
|---|---|
| `User.Read.All` | List users to find mailboxes |
| `Mail.Read` | Read messages and their MIME content |
| `Sites.Read.All` | List sites, libraries and download files |
| `Files.Read.All` | Only if OneDrive accounts are in scope |

`Mail.Read` as an application permission covers **every mailbox** in the tenant. To limit it, use Exchange Online RBAC for Applications and assign the app a management scope (e.g. a group of in-scope mailboxes) instead of the broad Graph grant.

## Certificate in Key Vault
1. Key Vault → Certificates → **Generate/Import** → self-signed, subject `CN=m365-export`, validity 12 months, content type PKCS#12, non-exportable **off** (the runbook needs the private key).
2. Download the **CER** (public part) → App registration → Certificates & secrets → **Upload certificate**.
3. The runbook reads the certificate via `Get-AzKeyVaultSecret -Name <cert name>` (Key Vault exposes the PFX as a secret).

## Azure RBAC
| Identity | Role | Scope |
|---|---|---|
| Automation account managed identity | Key Vault Secrets User | Key Vault (or the certificate) |
| Automation account managed identity | Storage Blob Data Contributor | The backup container |
| Hybrid Worker VM | none needed beyond network line of sight | — |
| Backup operators | Storage Blob Data Reader | The backup container (for restores) |

## Network
- Key Vault and Storage firewall: allow the Hybrid Worker's subnet (service endpoint or private endpoint).
- Automation is **not** on the trusted Microsoft services list, so sandbox jobs can't reach firewalled Key Vault/Storage.

## Rotation
Calendar reminder 30 days before the certificate expires: create a new version in Key Vault, upload the new CER to the app, test, remove the old CER.
