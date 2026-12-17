# Save, restore, and share data

[日本語](../ja/data-and-sync.md) · [README](../../README.md)

Keep the live database, logs, and the default full backup vault in the local environment folder (default `~/Documents/LocalWeb`). The data folder holds site files, shared settings, and saved database generations. See the setup guide for [switching local environments and returning to an earlier folder](setup.md#switch-local-environment-folders).

## Save and restore database generations

Use **Save Database** under **Database Generations** while the site is running. When the app publishes a new dump and its manifest, it shows the generation ID and time. It dumps InnoDB in a transaction. If other engines are present, writes to the managed MariaDB wait while the dump is in progress. Avoid schema changes during a save. A running site remains marked **Unsaved** after saving because it can still change. Opening the app, serving a site, and publishing a new generation are separate events. If a new generation from another Mac appears, review the history.

These screenshots use a sample site and a fictional Mac name.

![Database generation saved while the site remains running](../screenshots/save-database-en.png)

*After **Save Database**, check the generation ID and save time. The running site remains **Unsaved**, and cloud synchronization is separate.*

To stop one site, click **Stop and Save Database** in its details if it has a database, or **Stop** if it does not. Under **Start and Stop**, the button reads **Stop** when no database needs saving. Use **Stop and Save Database** under **Start and Stop** to stop services and save all serving sites with databases, as well as stopped sites with unsaved changes, a pending save, or a previous save failure. Quitting with ⌘Q or the app menu, or closing the window, saves the same sites. If ownership differs, the app skips that site and reports its name, ID and reason. During an interrupted full restore, **Stop and Save Database** is disabled. Normal quit and a CLI save of all sites skip the interrupted site, report why and save the others. If the temporary backup database is running, the app verifies its ownership and status and stops it before saving other sites on quit. If verification fails, the app reports an error and halts shutdown. Unsaved changes stay on this Mac.

App and CLI saves skip creating a generation when the DB matches a verifiable saved generation. The comparison skips only the standard dump header (tool, host and database name, and server version), the completion timestamp at the end, and the gzip header. Changes that WordPress core, plugins or cron write to the DB are saved when the usual save conditions are met. The app removes temporary comparison dumps after use. Saving to record a branch choice creates a generation even when the DB is unchanged. The app rechecks the shared history immediately before publishing, including when retrying a pending save.

![Dashboard after stopping services with the database matching a saved generation](../screenshots/stop-save-result-en.png)

*After **Stop and Save Database** under **Start and Stop**, the database matches the saved generation, so the site shows **Saved** and no new generation is created.*

If a newer generation is already visible in the shared history, **Stop and Save Database** under **Start and Stop** and normal quit do not publish a new generation from the older copy. If the app verifies that the local DB is unchanged, it skips saving and the next **Start** can use the latest shared generation. If the DB has changed or the app cannot compare it, the report shows the site name and ID followed by “was not saved to shared storage.” Check the reason and “Local backup:” path in the save result on the dashboard after **Stop and Save Database** or in the “Database save completed” dialog before the app quits. The app saves the dump locally to `backups/unpublished/<ID>/` with `pending.sql.gz`, `backup.json`, and `current.sql` when needed. The app reuses an existing unpublished backup with the same contents. These backups are outside count-based cleanup and stay there until you remove them. If the local backup fails during quit, the app stays open and offers **Retry**, **Cancel**, or **Quit Without Saving…**.

To review local changes, decompress a copy of `pending.sql.gz` (for example, `gzip -dc pending.sql.gz > pending.sql` in a separate working folder containing a copy of the dump). Inspect the relevant SQL and compare it with `current.sql` when present or with a separately decompressed copy of the shared dump. Take care to keep the backup files intact. After starting from the chosen shared generation, apply the changes you need through your site or database tools. The app has no operation to publish an unpublished backup directly to shared history.

The CLI’s `stop` only stops services. Use `save <site>` to stop serving and save a site, or omit the site ID to apply it to all sites. Use `save --keep-running <site>` to save while keeping the site running.

The app reports new generation publication separately from cloud synchronization. For each published generation, it checks macOS’s `ubiquitousItemIsUploaded` flag on both the archive and the manifest. Even when Google Drive for desktop has finished syncing, the app may show **Cloud synchronization is unconfirmed.** Check the sync app on both Macs before switching.

| State | Action |
| --- | --- |
| **Saved** | Wait for synchronization if you share the folder. |
| **Unsaved** / **Save failed** | Check the alert for the site name, ID and reason. Recorded save failures also appear on the dashboard below the service list. A failed stop-and-save leaves the site stopped and keeps local DB changes or a pending save. Check the site and MariaDB logs and available disk space, then retry with **Stop and Save Database** in the site details or under **Start and Stop**. A failed **Save Database** on a running site leaves it serving. On quit, **Couldn’t finish before quitting** offers **Retry**, **Cancel**, and **Quit Without Saving…**. Confirming **Quit Without Saving** leaves unsaved changes on this Mac. |
| **Newer generation available** | Use the usual **Start** after sync completes. If the existing local DB has unsaved changes, starting from the latest shared generation requires a known local generation on the single verified head’s `parent` chain, with no pending save. The app also checks that the local database and site registration have the same creation ID and that no restore or deletion is interrupted. When those conditions hold, the app backs up the DB before replacing it. If the safety checks block startup, **Start** is disabled. Check the site details for the reason, such as “The generation for the existing local database is unknown”. If the conditions change during startup, check the startup error. For incomplete sync, wait and click **Recheck**. Retry a pending save with **Stop and Save Database** and use **Resume Restore** for an interrupted restore. If the generation is unknown or automatic restore is otherwise unavailable, preserve any local changes you need, then use **Restore…** with a verified generation. |
| **Branched history** | If the creation IDs match and the branch is ready for review, select the affected site with the mouse or arrow keys, or click its **Start**. The chooser names the site and includes its ID. To reopen it, use **Choose a DB generation to adopt…** in the details or click **Start**. Clicking the already selected row again leaves the chooser closed. Each candidate shows its save time, source Mac, and generation ID. The matching candidate is marked “(local saved generation)”. No candidate is selected by default. Pick one, review the confirmation, then click **Adopt this generation**. **Cancel** or **Close** leaves the DB unchanged. When several sites have branches, each row shows **Branched history** or **Branched history (adopted, recorded on next save)**, and the branch reason appears only in the selected site’s details. The details show the adopted generation and, during the session in which you adopted it, the backup path. The next save records the choice in shared history. If you opened the chooser with **Start**, the app rechecks history and startup conditions before starting. If the history changes before adoption, wait for sync, click **Recheck**, and choose again. Unselected generations remain in shared history. |
| **Review incomplete generations or history** | Read the reason in site details. Wait for the manifest and its archive or pruning marker to sync, then click **Recheck**. |
| SQL restore failure | Check the error and the output of `sync status`. A failed trial restoration keeps the previous database. |

![Generation chooser for a site with branched database history](../screenshots/branch-chooser-en.png)

*For **Branched history**, compare the save time, source Mac, and generation ID before choosing a candidate.*

An explicit restore replaces the local database and keeps a backup under `backups/restore-*` in the local environment folder (local root). After selecting a generation to resolve a branch, you can run `start` to check the restored data before saving if the shared history still matches. If the history changes, check it with `sync status` and choose a generation again.

When **Start** backs up the local DB and uses the latest shared generation, it reports the generation and backup path under the local root’s `backups/restore-*`. The backup contains the original MariaDB data directory, including unsaved changes. If the backup or trial restoration fails, the original database and unsaved state are retained. If site startup fails after the restore succeeds, the error shows the backup path.

The site details and CLI `sync status` report old `.upload` and `.upload.manifest` files. For 30 minutes after modification they indicate an in-progress publication or sync. Older files block cleanup only and the app leaves them in place. `.icloud` placeholders still indicate incomplete sync. If sync does not finish, check the sync app on both Macs, confirm the relevant files are available locally, then click **Recheck** or rerun `sync status`.

When you save to resolve a branch, the app records the selected generation as the new generation’s `parent`. The optional `supersedes` field records the heads you did not select and removes them from the set of shared heads. Earlier manifests remain readable, and their archives are subject to the shared retention limit. Once sync finishes, run `start` on another Mac that meets the automatic restore conditions to restore the new shared head.

Set up the [bundled CLI](setup.md#bundled-cli-and-first-checks) before running these examples.

```sh
"$localweb" save --keep-running demo
"$localweb" save demo
"$localweb" sync status demo
"$localweb" restore demo --generation "<generation-id>"
```

## Create a full site backup

Use **Site Backups…** → **Create Full Backup** in site details or the bundled CLI command `site-backup create` to save a site’s files, registration and any database in `backups/full` under the local root by default. The retention settings below exclude full generations. See the [backup guide](backup.md) for file export, import as a new site on another Mac and restoration to the original site. Restrict access to the vault and exported files because full backups are unencrypted.

## Dump and pre-restore backup retention

In **Settings**, under **Dump and pre-restore backup retention**, set each site's shared dump limit (default 7 generations) and this Mac's pre-restore backup limit (default 2) to a whole number from 1 to 100. **Save limits** changes settings only. Each root stores its own settings under `config/retention/`. Existing configurations and generations need no conversion.

1. Click **Recheck** to see archive counts and sizes, pruned generations, backup counts and sizes, candidate names and estimated savings. Sizes count the logical bytes in files.
2. Shared pruning is off by default. Back up the entire shared root before pruning. Update every Mac to a build that understands pruning markers, wait for sync, then open **Enable shared dump pruning…** and click **All Macs are updated — enable pruning**. The shared root records the date, Mac, app version and build, and Settings displays the record. Version 1.0.0 build 5.0.0 treats pruned history as incomplete sync and blocks startup and new generation publication for the affected site. It leaves the data in place.
3. After shared pruning is enabled, the app checks the shared dump limit after publishing a new generation. It checks ordinary local pre-restore backups once the save record is committed or once a restore is committed and its journal is removed. You can also use **Clean up this site**. Pending saves, interrupted restores, branches, incomplete sync or conflicts can defer cleanup. The next publication retries cleanup. In **Settings**, click **Recheck** to refresh each site’s “Last automatic cleanup:” result and any current “Cleanup deferred:” reason. The head counts as generation one. The app traverses both the `parent` and `supersedes` links, retaining the configured depth and at least the configured number of available archives when the history contains enough. Ties in depth and this Mac’s current or explicitly selected generation can increase the retained count.
4. Shared cleanup leaves the manifest intact, creates an empty `<id>.<size>.<sha256>.pruned` file matching the manifest, then removes the archive. A pruned generation remains a verifiable ancestor and appears as **Pruned** in the list. A Mac whose local generation was pruned can resume from the latest shared head. If it has unsaved changes and its generation is on the single head’s parent line, it can back up the local DB before starting from the latest generation.
5. Review the displayed reason if cleanup is deferred for a branch, pending save, restore journal, incomplete sync, conflict copy, ownership mismatch or invalid history. If marker creation and archive removal arrive separately, wait for sync. If cleanup was interrupted, retry on the Mac that started it.
6. Local cleanup removes the oldest ordinary pre-restore backups whose site and directory identities can be verified. It protects active candidates and inherited restore journals, backups made when restarting from the latest shared generation with unsaved data or restoring a site with unsaved changes or a recorded save failure, backups made by automatic restore after completing a pending save, unidentified legacy `restore-*` directories, and backups from deletion, detachment or failed operations.

To turn off future shared cleanup, choose **Disable shared dump pruning** and wait for synchronization on every Mac. You can switch back to the older build directly only if shared pruning has never run. If archives were removed, stop work on all Macs and keep a separate copy of the current shared root to preserve newer work. Restore the entire pre-pruning backup and verify synchronization.

## Check same-name site data

Mac A deletes `example-site` and creates it again with the same site ID. The new registration gets a new **creation ID**. Sync carries the registration, files and saved generations. Each Mac keeps its live database outside the shared folder. On Mac B the earlier database still has the old creation ID. **Check same-name site data** warns you before startup. Sync alone cannot resolve the mismatch.

```mermaid
flowchart TD
    A["Mac A deletes and recreates<br/>the same site ID"] --> S["Shared folder<br/>New creation ID"]
    S --> B["Mac B detects an earlier local DB<br/>Start blocked"]
    B --> K["1. Keep an SQL archive on Mac B"]
    B --> D["2. Delete the earlier DB"]
    K --> N["Restore the new DB and start on Mac B"]
    D --> N
```

### Choose what to do with the earlier site

Stop edits on other Macs and stop serving the affected site on this Mac. Click **Choose What to Do with the Data…**. The review may temporarily start the registered MariaDB server.

Open **Compare the earlier and new sites**. Check creation IDs, database names, save times and source Macs. **Show Details** gives the full IDs. The earlier site’s name column shows its site ID. A dash (—) marks fields that do not apply, such as pending saves on the shared side. Check any unsaved or pending changes on this Mac.

![Same-name site review showing the last saves and options to archive or delete the earlier database, restore a separate site or cancel](../screenshots/same-name-site-en.png)

- **1. Archive the Earlier Database and Use the New Site (Recommended)**. Choose this if you are unsure or want to keep local changes. The app keeps `database.sql` and the earlier site’s local state and connection files in `backups/detached-<site-id>-<UUID>/` in the local environment folder. The SQL includes unsaved changes. A pending dump verified to belong to the earlier site is kept alongside it. Site files are excluded.
- **2. Delete the Earlier Database and Use the New Site**. Choose this only if you no longer need the earlier database. The app removes its internal recovery copy once the new site starts successfully. It does not compare the database contents with the previously applied generation. Changes found only on this Mac could be lost. Type the site ID and click the deletion button to confirm.
- **3. Restore as Another Site…** creates an independent site from a full backup. It leaves this Mac’s earlier database intact. Unsaved or pending changes and changes saved since the backup are excluded. After restoring, return to the conflict and choose **1 or 2** to use the recreated site.
- **4. Cancel** leaves the database and registration unchanged. Once the operation starts, you cannot cancel it.

Option 3 needs a supported, verified full backup in the selected vault with the same site ID and the **earlier local creation ID**. For multisite the original port and path must be available. Check the reason shown and use **Choose Vault…** if necessary. SQL alone cannot restore the site. If the backup is on another Mac, export a `.lws` file there and import it here. Check the destination before transferring the unencrypted `.lws` file. [Bring back a deleted site](backup.md#bring-back-a-deleted-site-or-restore-a-separate-copy) · [If the app quits unexpectedly while creating a copy](backup.md#if-the-app-quits-unexpectedly-while-creating-a-copy)

Options 1 and 2 require a single shared head with a verified manifest and dump, and proof that only this site uses the earlier database. If shared data fails verification, the app stops before archiving. Once the app has archived and verified the earlier data, it removes the earlier database and dedicated account from this Mac, restores the reviewed generation and starts the new site.

**For options 1 and 2, the shared registration, files under `htdocs/`, shared database generations and other Macs stay unchanged.** The app never publishes the earlier database as a generation of the new site. Leave creation IDs unchanged and never publish an earlier pending dump under the new registration.

The app checks free space on the volume containing the local environment folder at the start and again immediately before dropping the earlier database. The subtotal is twice the earlier database’s on-disk size plus the entire MariaDB data directory size plus ten times the size of the shared head’s `.sql.gz` file. Restoration copies the whole data directory. Add the greater of 512 MiB or 10% of the subtotal. The operation stops if a size cannot be determined.

Options 1 and 2 are blocked if ownership is uncertain. Option 2 is also unavailable for unsaved changes, a pending dump, an unresolved branch choice, a failed save or retry record, or an unknown save state. If the app cannot rule out DB Administration writes or verify who owns a pending dump, neither option can proceed. See [When a site cannot start](#when-a-site-cannot-start).

### Progress and recovery after an interruption

The stages are **Checking shared data…** → **Archiving the earlier database…** → **Verifying archived data…** → **Removing the earlier local database…** → **Restoring the new database…** → **Checking site settings…** → **Starting the site…**

If a step fails, check the earlier database status, the SQL file location and verification result, whether other sites were republished and what to do next. Restore and startup results show the last confirmed steps. Recheck the dashboard for current status. If the shared head changes between removal of the earlier database and restoration of the new one, the app keeps the SQL and stops before restoring.

If option 2 fails before startup, an existing copy is marked **Kept for recovery** and will not be removed automatically later. After startup, if deletion is refused before the folder is renamed, the copy is also marked “Kept for recovery”. If deletion is interrupted after the rename, you can still see the recovery copy’s location and remaining files after closing the record. Look for “deletion interrupted” in [Archived data (this Mac)](backup.md#manage-archived-data).

If the site list changes during an interruption, for example when another site is added, the app checks the target and shared folder again. If the target registration is unchanged and database ownership is still exclusive, confirm the change to continue.

An interruption leaves `state/.site-resolution-<UUID>.json` in the local environment folder. Finish with the same version before [replacing the app](setup.md#replace-the-app). Avoid all vault operations in older versions. Reopening the app does not resume work automatically. Leave the record in place and recover any interrupted database restore first. Until recovery finishes, the app blocks normal startup, saves, archiving, restores and deletion for this site, imports or duplication into it and deletion of the referenced archive. It also defers local environment switches. Use only the action offered.

| Where work stopped | Next action |
| --- | --- |
| Before removal, earlier database intact | **Close Record** keeps even a partial archive. Review the choices again. |
| Detaching the earlier database or restoring the new one | **Restore the New Database and Start** checks the archived SQL and remaining data before continuing. If the earlier database account or its privileges have changed, the app stops and keeps the interruption record. If the earlier database is still present, the app closes the record without starting the site. Review the choices again. Confirm any change to the shared head. |
| New database restored, site not started | Fix the startup issue and click **Start Site**. If the shared head has advanced, use **Close Record** to keep the restored database and archived SQL, then review the site on the dashboard. |
| Removing the copy for option 2 | **Keep Recovery Copy and Close Record**. Check the remaining copy. |

## When a site cannot start

If several problems overlap, the app shows which one to resolve first and withholds destructive actions. For confirmed differences in creation IDs, follow [Check same-name site data](#check-same-name-site-data).

| Cause | What to do |
| --- | --- |
| Sync incomplete | Check that the files have downloaded on both Macs and click **Recheck**. |
| Missing manifest | Use **Retry pending database save** for that site if offered. Otherwise, locate the matching `.json` on the source Mac and retrieve it with its dump. |
| Corrupt dump | Stop the restore and obtain an intact copy of the same generation from the source or a backup. |
| Multiple heads | On a Mac that offers the generation chooser, compare times and source Macs, adopt a generation and save. |
| Unsaved local changes | For the same creation ID, preserve your changes and use **Stop and Save Database** if saving is available. |
| Local database of unknown origin | Avoid overwriting it. Check the local environment folder, registration and connection settings. This review cannot establish trust in an unregistered older MariaDB data directory. |
| Legacy registration | Check the registration and save history on the original Mac. Never guess a creation ID. |
| Interrupted restore | Use **Resume Restore** or, for a full restore, **Full Restore Recovery**. |
| Interrupted deletion | Use **Finish Deletion** to review the record and remaining items. |
| Interrupted same-name site resolution | Follow [Progress and recovery after an interruption](#progress-and-recovery-after-an-interruption). |

## Archive local data with mismatched ownership

To archive local data with mismatched ownership without starting the new site, first stop serving the affected site. In the dashboard, open the site details, click **View Details…**, then choose **Archive Local Data…**. Review which data will be archived and any reason a DB or account will be kept. Confirm with **Archive** and check the resulting location under the local root’s `backups/detached-*`. The operation preserves the shared site registration and saved generations.

Both the app and CLI write `archive.json` for each new archive. Failure to write the record stops the operation before database removal. Check [Archived data (this Mac)](backup.md#manage-archived-data) to see whether the archive includes SQL.

From the CLI, review the dry run, then replace `<UUID>` with the displayed plan token to archive.

```sh
"$localweb" site archive-local --id demo --dry-run
"$localweb" site archive-local --id demo --yes --plan-token "<UUID>"
```

## Back up and share across Macs

Back up the entire data folder, including `htdocs/`, `config/`, `sites.json`, and all manifests, remaining archives and pruning markers in `db-dumps/`. Stop and save before copying. Keep local backups separately if needed. Restore by selecting the complete data folder and reviewing the generations before starting. The local root contains live DB files, sockets, runtime configuration, logs, and local backups. Keep it on each Mac outside synced storage.

Use offline availability or mirroring with a cloud provider such as Google Drive, Dropbox, OneDrive, or iCloud Drive. On the next Mac install the same required formulae, choose the existing data folder and match the site port, particularly for multisite. On the original Mac, click **Stop and Save Database** under **Start and Stop** or quit normally, and check that the databases you need were saved. Then confirm synchronization on both Macs in your sync app, such as Google Drive for desktop. Start the site on the next Mac after sync finishes. Work on each site from one Mac at a time. If you save before the other Mac’s update has arrived, sync can later reveal a branch.

## Share Apache and PHP settings

Edit `config/apache.conf` and `config/php.ini` under the data folder. Setup and service startup create commented templates for files that are missing.

- Apache reads `config/apache.conf` in the serving virtual host. `${LWS_SHARED_ROOT}` refers to the data folder and `${LWS_HTDOCS}` refers to `htdocs`. For example, use `SetEnv CONTENT_ROOT "${LWS_HTDOCS}"`. Supported settings include `DirectoryIndex`, `IndexIgnore`, `Header`, and `AddType`. The check rejects `Listen`, `LoadModule`, `Include`, `<VirtualHost>`, and line continuations.
- PHP-FPM reads `config/php.ini` after Homebrew's `php.ini`, its `conf.d`, and the app's local defaults for the selected series. For example, use `memory_limit = 256M`.

After editing, use **Start** in the current mode or **Reapply Settings** for a running site. With the CLI, rerun the same `start` or `htdocs start` command. If validation fails, the app reports the file and error and keeps the running configuration. Runtime configuration, database files, logs, PIDs, and sockets stay in the local root.

Shared PHP ini settings apply to FPM only. WP-CLI uses the CLI’s main ini and the app clears its scan directory.

## Change database series

The app currently manages MariaDB 11.8. To change series, use an app version that supports the target series and verify the change in an isolated setup first.

1. Stop and save the sites on the current series. Verify the archives and confirm synchronization is complete.
2. Create a separate test data folder and local root. Initialize a new database directory with the target series and restore the logical dumps from the test data folder.
3. Verify collations, database objects, site reads and writes, and another save and restore.
4. Switch to the verified series and data directory. Keep the old directory and saved generations available for rollback.
