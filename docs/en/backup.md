# Back up and restore a site

[日本語](../ja/backup.md) · [README](../../README.md) · [Database generations and working across Macs](data-and-sync.md)

| Goal | Operation | What happens |
| --- | --- | --- |
| Carry daily database changes between Macs | **Stop and Save Database** or `save demo` | Saves database changes under `db-dumps/demo/` in the data folder. Site files are separate. |
| Keep a snapshot before editing a site | **Create Full Backup** or `site-backup create` | Saves a generation under `backups/full/` in this Mac’s local environment folder (local root) by default. |
| [Recover a deleted site](#bring-back-a-deleted-site-or-restore-a-separate-copy) | **Restore as Another Site…** or `site-backup import --generation` | Registers a separate site from a full backup in the vault. |
| Take a single file to an SSD | `create --output` for a new generation or `export` for an existing one | Writes the specified file and keeps the vault generation. |
| Create a separate site from a file | `import --from` | Adds a new registration at an unused location, including on another Mac. |
| Return the original site to an earlier state | `restore --generation` under `site-backup` | Replaces shared files and the local site database on the original Mac. |

**Full backups are unencrypted.** They can contain database contents, passwords, personal data, keys and salts from `wp-config.php`, and secrets from `.env`. Restrict access to both the vault and exported files, and check the transfer destination. Checksums cannot authenticate the author. Restore only backups you trust.

## Back up and restore in the app

Open **Back Up and Restore…** from the app menu or main window to browse **Full Backups** or import a file. No site selection is needed. To create a backup or replace the original site, use **Site Backups…** in that site’s details.

![Back Up and Restore button at the bottom left of the empty site list](../screenshots/backup-restore-empty-en.png)

### Before deleting a site

In **Delete Site…**, leave **Create a full site backup before deleting (recommended)** on. The backup includes the registration, files and any managed database. Check the [deletion plan](sites.md#delete-a-site) and the vault before confirming. If you turn this off, a deletion SQL copy alone cannot bring back lost files. Check who can access the unencrypted backup in the vault.

```mermaid
flowchart LR
    A["Confirm deletion with backup"] --> B["Save and pin in the vault"] --> C["Verify and recheck the site"] --> D["Delete the site, keep the backup"]
```

If backup, verification, export or the final check fails, deletion does not start. A completed backup survives an interruption. Retrying can reuse a verified generation if the site is unchanged. Otherwise a new generation may take more space. If deletion has already started, use **Finish Deletion**.

Each generation uses disk space. The default vault is `backups/full/` in this Mac’s local environment folder. Allow extra space for an exported copy. Full backups are never pruned automatically. Before deleting a pinned generation, verify a second copy, then use **Unpin Generation**. Frozen generations are also protected. You cannot unpin or delete a generation used by an unfinished deletion on this Mac.

To resume deletion, reconnect the original vault and check the pre-delete generation. If it was unpinned, expand **Show Details** for that generation and choose **Pin Generation** before resuming. If you stop, **Discard Interruption Record** leaves completed deletion steps in effect. See [If deletion is interrupted](sites.md#if-deletion-is-interrupted).

### Bring back a deleted site or restore a separate copy

```mermaid
flowchart LR
    A["Full backup"] --> B["Review an unused destination"] --> C["Separate site, new creation ID"]
```

To restore the original site or a separate copy, import a file or duplicate a site, keep the local environment folder (which holds the staging area) and `htdocs` on the same volume. Otherwise the operation stops before creating anything.

1. Open **Back Up and Restore…** → **Full Backups**, even if the site list is empty. If needed, switch vaults with **Choose Vault…**. Check the site ID, creation ID and date. Look for **Before site deletion** and **Pinned** if you used the default deletion options.
2. Click **Restore as Another Site…** on the generation or in the deletion result. No export is needed. For a vault other than the default local vault, select **I trust the backup from this vault** only if you know its source.
3. Edit the proposed name and site ID if needed. The app tries `-old`, then `-old-2` and so on, shortening the base to fit 32 characters. Check the path under `htdocs`, the managed database name (`lw_` plus the proposed ID) and PHP series where applicable.
4. Click **Review Plan**. Resolve any conflicts and review again. Check the URL and destination, then click **Restore as Another Site**. The new site has a new creation ID and stays stopped. Existing sites are never overwritten. Check connections before starting it.

![Restore as Another Site showing the source alongside the proposed name, site ID, relative path and PHP series](../screenshots/restore-as-another-site-en.png)

The app leaves the `DEFINER` of views, triggers, routines and events unchanged. If they specify the original database account, restore verification under a different database name may fail because of permissions. Use the original database name if it is available.

If an import cannot be rolled back, the app lists what remains and identifies any items it could not check. Review these items before trying again. [If the app quits unexpectedly while creating a copy](#if-the-app-quits-unexpectedly-while-creating-a-copy)

The app checks only the selected vault. If the backup is on another Mac, [transfer a .lws file](#move-to-another-mac). With only SQL you need a separate copy of the site files. For WordPress multisite, the whole network must fit at the original localhost port and path, even under a new ID. A folder left at that path blocks the restore.

### Keep a copy before editing

For a site with a database, close phpMyAdmin and resolve any pending database save first. Full backup creation may be unavailable while serving `htdocs` or while a restore or deletion is interrupted.

1. Stop writes from other Macs and external tools. Select the site and choose **Site Backups…** → **Full Backups** in site details. Serving may pause briefly during capture.
2. Check the path shown under **Vault**. On first use, click **Create Vault Here** if needed. **Choose Vault…** opens an existing vault. To create one elsewhere, use **New Vault Location…** and select an empty, owner-only folder. For a shared vault, wait for sync on all Macs and approve each operation separately.
3. Restrict access to the vault and exported files because full backups are unencrypted. For a portable copy, select **Also save a file when creating the backup (keep the vault generation)** and choose an unused filename. Click **Create Full Backup**.
4. Select the generation by site and date and expand **Show Details**. Check the full generation and creation IDs, then click **Verify Generation**. **Pin Generation** protects one entry against deletion. **Freeze All Generations** protects the group with the same site ID and creation ID. If the generation representing the freeze changes, review the updated list before unfreezing. **All Generations** also shows backups of sites no longer registered.

If the generation representing a freeze is missing, the whole group stays protected. Reconnect the original vault and wait for sync. If you deleted that generation, verify the remaining ones and export them elsewhere. Do not manually delete freeze files or recovery records.

### Put the original site back

1. Stop the site on every Mac, wait for sync and resolve any conflicts. On the original Mac, open **Site Backups…** in site details and select the generation in the original vault. The site and creation IDs must match. The app also checks the registration and folder identity.
2. Expand **Show Details** and click **Restore This Generation**. Check which files and managed database will be replaced. Compare the original and current URLs. Restoring the same site leaves URLs unchanged even if the port has changed. Confirm that you stopped the site and checked sync, then proceed. The app saves the current state first and freezes the generations for this registration. Note the pre-restore generation ID in the result.

**Shared file changes sync to other Macs.** The local database may be shared on the next save or at quit. You cannot overwrite an existing site with a standalone `.lws` file.

### Move to another Mac

1. Select a generation, expand **Show Details** and click **Export Selected Generation…**. Check the [output location requirements](#write-a-portable-file) and save a new `.lws` file on an SSD or other trusted medium. Check the destination before transferring the unencrypted `.lws` file.
2. Complete [setup](setup.md) on the destination Mac. Choose **Import from Backup File…** under **Back Up and Restore…** → **Full Backups**. You can also import when the site list is empty. Click **Choose Backup File…**, check the verification result and confirm trust only if you know its source.
3. Choose an unused site ID, path relative to `htdocs` and, if applicable, database name. You can use **Suggest Another Target**. Click **Review Plan**, resolve conflicts and check the destination, URL, PHP series and database name. Click **Import as New Site**. [If the app quits unexpectedly while creating a copy](#if-the-app-quits-unexpectedly-while-creating-a-copy)

### Duplicate on this Mac for testing

1. Click **Duplicate Site…** in the original site's details. If you change the proposed values, click **Check Destination**. Allow for a pause in serving and space for a temporary generation, extracted files and a database test restore.
2. Click **Capture Temporary Backup and Review Plan**. Compare the IDs, paths and database names, check the URL and notices, then click **Create Copy**. Reviewing again uses the same snapshot and excludes later edits. The app removes the temporary vault after use. Create a separate backup if you want to keep a generation. [If the app quits unexpectedly while creating a copy](#if-the-app-quits-unexpectedly-while-creating-a-copy)

Planning an import or duplication may temporarily start the database. A plan does not reserve a site. Review again if the file or registry changes. New sites stay stopped. Check the following before starting the site in site details and clicking **Open Site**.

- Static sites keep absolute links. A single PHP file must be directly under `htdocs`. No neighboring files are included.
- For generic PHP, inspect the copy's configuration and includes. Check that the host, database name and user do not point to the original database. External databases are excluded. Custom connections are not rewritten and may go undetected.
- WordPress single-site URL migration requires WP-CLI. Before duplication, the app checks the WP-CLI version using the selected PHP. Duplication is blocked if `WP_HOME` or `WP_SITEURL` cannot be determined or would force a different URL, or if path rules in `.htaccess` cannot be converted safely.
- Restore or import multisite as a whole network at the original localhost port and path. You cannot duplicate it on this Mac or import a child site alone.

### If an operation does not finish

- **Site stays stopped.** During backup or full restore, sync can replace a site’s folder or file or change its registration. If the app detects such a change, it keeps the site offline, retains any saved backup and continues serving other verified sites. Check the folder and sync status, then start the affected site when recovery is complete.
- **Apache stops.** If applying the configuration after excluding a site fails, the app retries with verified sites only. If that fails too, it stops Apache to avoid serving the old configuration. Check the settings and start the sites again.
- **Full restore fails before the database switch.** Rolling back the files keeps the current database, including changes made since the files were set aside.
- **Interrupted full restore.** Open **Full Restore Recovery** from the warning on the original Mac and select the original vault. Choose an available action. Once a restore or rollback has been verified, only **Finish Recovery** is available. It leaves files, the database and any later edits intact. Finishing requires only the restored generation, or the pre-restore generation after a rollback. If the pre-restore generation is still available, you can restore it from the vault as usual after finishing. The app saves the current state first. If no action is available, keep the records and generations and check the reason shown and the sync status.
- **Generation cannot be verified.** Before finishing, the app and CLI fully verify the restored generation (the pre-restore generation after rollback). If it is missing or damaged, recovery stays open and the record is kept. Keep the site, reconnect the original vault and wait for sync. Resume once an intact copy of that same generation is available. Problems detected in an unneeded generation are reported with its ID and do not block completion.
- **Only export failed.** Note the saved generation ID, check space and permissions and use **Export to Another Location…**. No new capture is needed.
- **Temporary files remain.** Note the location and reason shown and restrict access to the unencrypted files. Keep any files you cannot identify.
- **Another operation is running.** Wait for the app or CLI operation to finish, reload the list and retry.

### If the app quits unexpectedly while creating a copy

Restoring as another site, importing a file and duplicating a site leave the original site and existing databases unchanged. The new site appears in the list only after all checks pass and registration finishes. **Full Restore Recovery** does not cover these operations.

1. First reopen the app, reload the site list and check the intended site ID. If it is registered, do not create another copy.
2. Even without a registration, you may find a working folder (`dumps-staging/full-<UUID>/`), a new database and database account, connection settings, `htdocs/<new path>` and local state (`state/<ID>.json`). **Serving the entire `htdocs` root makes unregistered folders reachable by URL.** Stop serving it until you finish checking.
3. If the site is missing, retry with a different, unused site ID, path and database name (if applicable). The app refuses names still in use and overwrites nothing. Delete leftovers only after confirming that this operation created them and you no longer need them.

The app does not schedule backups or sync them to the cloud.

## Choose what to save

| Compare | DB generation | Full backup | Full backup before deletion | Archived local DB | SQL saved at site deletion |
| --- | --- | --- | --- | --- | --- |
| Main use | Daily changes | Restore or move | Recover a deleted site | Keep earlier data | Inspect a deleted DB |
| Contents | Dump and manifest | Files, registration, managed DB if any | Same contents, pinned | State and connection files, pending dumps. SQL may be absent | Dedicated DB dump |
| Location | Data folder’s `db-dumps/` | Vault (local by default) | Selected vault | Local `detached-*` | Local `deleted-*.sql` |
| Shared across Macs | If synced | Local by default | Local by default | No | No |
| Whole-site restore | No | Yes | As a new site after deletion | No | No |
| Restore under another name | No | Yes | Yes | No | No |

In the local environment folder, the default vault is `backups/full/`. Local archives use `backups/detached-<id>-<UUID>/` and deletion SQL uses `backups/deleted-<id>-<UUID>.sql`.

## Manage archived data

In **Back Up and Restore…**, choose **Full Backups** for whole sites or **Archived data (this Mac)** for local copies such as those kept when [a site was recreated](data-and-sync.md#check-same-name-site-data). You can review entries directly under `backups/` in the local environment folder even after the site registration is gone. If the data folder cannot be loaded, use **Manage Archived Data…** in the main window to inspect archives on this Mac.

If the list is filtered, select **Show all sites**. Check the site ID, SQL size, status and archive time. Look on the Mac where you archived the data. For an older deletion SQL file, the app shows the database name and creation ID only when it can match reliable records. Check the reason for **Unknown**. File creation time is for reference only.

![Archived data on this Mac showing SQL saved at deletion and why the database name and creation ID are unknown](../screenshots/archived-data-en.png)

- For **new archives**, the app compares the files in `detached-<id>-<UUID>/` with the sizes and SHA-256 hashes recorded in `archive.json`.
- Only older `detached-*` folders containing recognized regular files appear as **Legacy format (no hash recorded at creation)**. Links and subfolders are excluded.
- **SQL saved at deletion** identifies a `deleted-<id>-<UUID>.sql` file saved before removing the database. For legacy archives and deletion copies, the only integrity check is the SQL dump’s completion marker.

If option 2 starts the site but deletion is refused before the folder is renamed, the copy is marked “Kept for recovery”. If deletion stops after the rename, look for “Recovery copy (deletion interrupted)” and open the details to see its `.retiring-<UUID>/` location and remaining files even after closing the record. An incomplete copy cannot be exported or deleted.

An external client can still write to the earlier database between connection checks, so pause external writes until the operation finishes.

Verification does not test-import SQL into a separate MariaDB instance. If a check fails, keep the original files and review the details for the reason. This list excludes `restore-*`, `unpublished` and temporary duplication vaults (`duplicate-*`). The app does not automatically prune retained archives.

1. Use **View Details** to check the contents and integrity result and **Open in Finder** to locate the item. Some archives contain no SQL.
2. In **Export SQL File…**, choose an unused name outside the local environment folder, shared folder and all vaults. Avoid symbolic links. Export never overwrites a file. You can cancel during the copy.
3. In **Delete Archived Data…**, check the target, date and size. **Deletion cannot be undone.** The app refuses deletion if unfinished work or a recovery record references the item, the item or its members changed since listing, or another operation is using it. Reload the list after the operation finishes.

If the app is forcibly closed while **Delete Archived Data…** is removing a folder, an unlisted `.retiring-<UUID>` folder can remain in the local `backups/` directory.

### Inspect an archived SQL file

**An SQL file is not a full backup.** It contains no site files or settings. You cannot import it as a `.lws` file or have the app automatically rebuild the site from it.

1. Leave the archive intact. Open the exported SQL in a text editor to inspect it without executing it. Restrict access to SQL and connection files because they can contain sensitive data.
2. To load the data, first create a **new, empty database** such as `example_review` on a test MariaDB server isolated from existing sites. Use only trusted SQL. Stop if `USE` or a qualified name points to another database, or if you are unsure what a statement will do.
3. In phpMyAdmin on the test server, sign in with an account limited to that database. Select the new database, double-check its name and confirm it is empty. Use the import page to load the exported SQL. Never overwrite an existing site’s database.

## Run the bundled CLI in Terminal

Complete [setup](setup.md), then run the following in Terminal. No PATH change is required. If the app is elsewhere, drag it from Finder into Terminal to see its actual path. Replace the part through `.app` and keep the quotes around the path.

```sh
localweb="/Applications/Local Web Stack.app/Contents/MacOS/localweb"
"$localweb" site-backup --help
```

Use the same Terminal session below. Replace `demo` with a registered site ID. Capture may briefly pause the site. Stop writes from other Macs and external tools too.

## Storage and coverage

The data folder can be local or shared. Database generations use `db-dumps/<site ID>/<generation ID>.sql.gz` and a matching `.json` in that folder. Keep the local root (default `~/Documents/LocalWeb`) outside synced storage. Each full generation uses `<local root>/backups/full/<UUID>/` with `generation.lws`, `receipt.json` and the management file `.reservation`. Leave these files together and unedited.

Full generations include registration fields, an inventory and checksums. Capture includes hidden files, `.htaccess` and empty folders under the registered site. Links and special files block capture.

| Site | Files and database |
| --- | --- |
| Static | Registered folder contents. No database. |
| PHP without a database | Registered folder and PHP series. A single-file registration captures only that PHP file. |
| PHP with a database | The PHP backup plus a logical dump of the registered schema and database metadata. |
| WordPress | Core, configuration, themes, plugins and uploads within the site, plus the database. |
| WordPress multisite | Files, settings and database for the whole network. Individual child sites cannot be separated. Keep the original localhost port and path. |

The backup excludes other sites, the complete `sites.json`, shared Apache/PHP configuration, the PHP runtime, the MariaDB data directory, past database generations and local connection files `accounts.json` and `db-<site ID>.php`. Install the required PHP series and a compatible MariaDB on the destination. [Back up the whole data folder separately](data-and-sync.md#back-up-and-share-across-macs) to preserve shared settings and history.

## Create and list generations

```sh
"$localweb" site-backup create --site demo
"$localweb" site-backup list
"$localweb" site-backup list --site demo
```

`vault` gives the absolute path to the vault and `archivePath` gives the absolute path to the internal file just created. Check the site, date and purpose in `generations`. After `read` below, paste the chosen `generation` UUID without quotes and press Return. `verify` (also called `check`) reads and checks the entire archive. If the generation ID does not exist, the CLI reports that the generation was not found. Check the vault and the ID in `list`.

```sh
read -r g
"$localweb" site-backup verify --generation "$g"
```

For a shared vault, set `data` to your actual data folder and choose a new name or an empty, private directory. The vault requires owner-only permissions. Repeat the same options for each operation on that vault. `--allow-shared-vault` cannot guarantee sync completion. Avoid concurrent operations on different Macs. Check who can access the unencrypted backups before sharing.

```sh
data="$HOME/Web Data"
"$localweb" site-backup create --site demo --vault "$data/private-vault" --allow-shared-vault
"$localweb" site-backup list --vault "$data/private-vault" --allow-shared-vault
```

## Write a portable file

Give `--output` a path including the file name. Create the parent directory first. Relative paths start in the current directory (the import option `--path` is relative to `htdocs`). No extension is added. Existing files, links and directories are refused. Choose a location outside the vault, local root, `htdocs` (including the site), shared `db-dumps` and shared `config`. Restrict access to the unencrypted output file.

The output path cannot pass through a symbolic link, except for the macOS aliases `/tmp`, `/var` and `/etc`. Use the actual mount point under `/Volumes/` for an external SSD or the real folder path for a sync service.

Export an existing generation to your home folder and verify it. `destination` gives the absolute output path and `fileName` gives the file name.

```sh
file="$HOME/demo.lws"
"$localweb" site-backup export --generation "$g" --output "$file"
"$localweb" site-backup verify --from "$file"
```

To capture a new generation and write a copy to an external SSD, confirm the drive is mounted and substitute the actual volume and folder names under `/Volumes/`. Allow space for both the internal generation and the exported copy.

```sh
"$localweb" site-backup create --site demo --output "/Volumes/外付け SSD/バックアップ 2026/demo.lws"
```

## Import a vault generation

Both `--generation` and `--from` require the [same volume for staging and `htdocs`](#bring-back-a-deleted-site-or-restore-a-separate-copy).

To restore a separate site directly from a vault, use the generation ID from `list`. Review the proposed destination and conflicts. If needed, specify `--name`, `--site`, `--path`, `--schema` or `--php`. Preview again and repeat the same options with `--confirm` in place of `--dry-run`.

```sh
"$localweb" site-backup import --generation "$g" --dry-run
```

## Import as a new site

This example copies a site registered as a folder on the same Mac. Choose an unused site ID, path relative to `htdocs` and database name. Omit `--schema` for a site without a database.

For a single-file PHP site, specify a file directly under `htdocs`, such as `--path demo_copy.php`, in both the preview and confirmation commands. WordPress multisite requires the original localhost port and path. You cannot copy it to a different path or port. For single-site WordPress, `site-backup import --from` adjusts paths in `.htaccess` for the destination just as the app does.

Preview the plan first. Omitting both `--dry-run` and `--confirm` also gives a preview.

```sh
"$localweb" site-backup import --from "$file" --site demo_copy --path demo_copy --schema lw_demo_copy --dry-run
```

Review `registry`, `destination`, `schema`, `url` and `conflicts`. Change any conflicting values and preview again. Once the plan is clear, confirm with the same values.

```sh
"$localweb" site-backup import --from "$file" --site demo_copy --path demo_copy --schema lw_demo_copy --confirm
```

**On another Mac**, you only need the exported file. Complete setup, set `localweb` and `file`, then run `verify --from` and the import steps above. Omit all three overrides if the original ID, path and database name are free. Import always adds a new site. Importing a file does not add a generation to the vault. [If the app quits unexpectedly while creating a copy](#if-the-app-quits-unexpectedly-while-creating-a-copy)

Restoring an existing site on another Mac is unsupported. Restore checks the creation ID, registration, managed folder identity and database ownership. A synced folder with the same name has a different identity, and a new import gets a new creation ID. For routine handoffs, use [shared database generations](data-and-sync.md).

## Restore the original site

Stop the site on every Mac, let sync finish and resolve conflicts. Double-check the original site and generation before proceeding. **Restore replaces current site files and the site database.** Shared files propagate to other Macs. The next database save publishes the restored contents.

```sh
"$localweb" site-backup restore --site demo --generation "$g" --confirm-shared-files
```

Restore first captures a full generation with `purpose` set to `pre-restore` and reports its ID in `beforeGeneration`. `restore --from FILE` is unsupported. Recovery records depend on the vault and its generations.

After an interruption, use the original Mac and vault. Once the site has been verified, `--resume` checks the required generation again before restoring service and cleaning up recovery files. Omit `--generation`. To continue the restore, run the following.

```sh
"$localweb" site-backup restore --site demo --resume --confirm-shared-files
```

Use this command instead only to roll back before verification is complete.

```sh
"$localweb" site-backup restore --site demo --rollback --confirm-shared-files
```

If the generation needed to finish `--resume` or `--rollback` is missing or damaged, `localweb` exits with status 1 and keeps the recovery record.

## Retention and failures

- Shared dump pruning is off by default. When enabled it targets seven generations by default. Each Mac normally keeps two ordinary pre-restore database backups. [Protection and deferral rules](data-and-sync.md#dump-and-pre-restore-backup-retention) apply. Full generations are outside these limits and are never pruned automatically.
- Under `site-backup`, `pin` / `unpin` protect or release one generation. `freeze` / `unfreeze` cover all generations with the same site ID and creation ID. A full restore freezes that group. Select the target with `--generation "$g"`. `site-backup delete --generation "$g"` removes an unprotected generation without prompting. This excludes generations used by an unfinished deletion on this Mac. Verify another copy first.
- A failed destination precheck prevents capture. If export fails after capture, run `site-backup list` in the same vault and look for the generation ID shown in the error. Check free space, permissions and the file name, then retry with the displayed `export` command. After an interruption, remove leftover `.export-*` files in the output directory only after confirming that export has stopped and those temporary files are no longer needed.
- Exit code 0 means success. An import plan with conflicts also returns 0, so check `conflicts`. Syntax errors and option conflicts caught by the CLI parser return 2. Processing errors return 1, including missing options detected during processing, such as `export` without `--output` or `restore` without `--confirm-shared-files`.
- Standard output is formatted JSON by default. `--json` produces one line and sends failures to standard error as `{"error":"…"}`.

## Shell script

This example creates a timestamped file and returns the exit code of the first failed operation. Adjust the app path and site ID as needed.

```sh
#!/bin/sh
localweb="/Applications/Local Web Stack.app/Contents/MacOS/localweb"
file="$HOME/demo-$(date +%Y%m%d-%H%M%S).lws"
"$localweb" site-backup create --site demo --output "$file" --json || exit $?
"$localweb" site-backup verify --from "$file" --json || exit $?
```
