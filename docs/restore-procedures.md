# Restore procedures

Restores are manual: find the item in the container, download it, put it back.

## A mail item
1. Storage browser (Azure portal) or Azure Storage Explorer → container → `mail/<date>/<user@domain>/`.
2. Find the message by the received-time prefix in the file name, download the `.eml`.
3. Open the `.eml` in Outlook and drag it into the user's mailbox (or forward it to the user).

Bulk example with AzCopy (signed in as a Storage Blob Data Reader):
```cmd
azcopy login
azcopy copy "https://stm365backup01.blob.core.windows.net/m365-export/mail/2026-11-30/jdoe@contoso.com/*" "C:\Restore\jdoe" --recursive
```

## A file or folder
1. Container → `sharepoint/<date>/<tenant>.sharepoint.com/sites/<site>/<library>/<path>`.
2. Download the file/folder (AzCopy for folders), upload it back to the library (or a "Restored" folder).
3. Note: version history and permissions are not part of the export; the restored file is a new version.

## Restore drill (quarterly)
- Restore one message and one file to a test location.
- Record date, item, time taken, and who checked it, in the compliance evidence folder.
