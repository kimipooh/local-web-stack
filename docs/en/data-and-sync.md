# Save, restore, and share data

[日本語](../ja/data-and-sync.md) · [README](../../README.md)

Keep the live database, logs, and backups in the local environment folder (default `~/Documents/LocalWeb`). The data folder holds site files, shared settings, and saved database generations. See the setup guide for [switching local environments and returning to an earlier folder](setup.md#switch-local-environment-folders).

## Save and restore database generations

Use **Save Database** under **Database Generations** while the site is running. The app publishes the dump and metadata to the data folder and shows the generation ID and time. It dumps InnoDB in a transaction. If other engines are present, writes to the managed MariaDB wait while the dump is in progress. Avoid schema changes during a save. A running site remains marked **Unsaved** after saving. If a new generation from another Mac appears, review the history.

When finished, click **Stop and Save**. Quitting with ⌘Q or the app menu, or closing the window, saves serving sites before stopping services. If saving fails, retry, quit without saving, or cancel. The CLI’s `stop` only stops services. Use `save` to publish a generation. Omitting the site ID saves all sites.

When sharing the data folder, wait until the first Mac shows **Saved**, then confirm sync has finished on both Macs before starting the site. The conditions for automatic restoration are listed below.

| State | Action |
| --- | --- |
| Saved | Wait for synchronization if you share the folder. |
| Unsaved / Save failed | Click **Stop and Save**. If saving fails, check the site and MariaDB logs and available disk space. |
| Newer generation available | The app restores the newer generation at startup if the shared history is valid and has one head, the local database’s generation is known, and there are no unsaved changes. A Mac without a local database can also restore if it has no unsaved changes or unknown local generation. If there are unsaved changes, review the history. Click **Stop and Save** to keep local changes, or click **Restore…** on the shared generation to use it. |
| Branched history / detail message about an unknown local generation | Review the history and click **Restore…** on the verified generation you want to use. To resolve a branch, click **Stop and Save** to publish a new generation. The other generations are retained. |
| Review incomplete generations or history | Verify that sync has finished and that both the manifest and archive have arrived. Review the issue details. For an explicit restore, choose a verified generation from the list. |
| SQL restore failure | Check the error and the output of `sync status`. A failed trial restoration keeps the previous database. |

An explicit restore replaces the local database and keeps a backup under `backups/restore-*` in the local environment folder (local root). After selecting a generation to resolve a branch, you can run `start` to check the restored data before saving if the shared history still matches. If the history changes, check it with `sync status` and choose a generation again.

When you save to resolve a branch, the app records the selected generation as the new generation’s `parent`. The optional `supersedes` field records the heads you did not select and removes them from the set of shared heads. The app keeps the dumps and can still read earlier manifests. Once sync finishes, run `start` on another Mac that meets the automatic restore conditions to restore the new shared head.

Set up the [bundled CLI](setup.md#bundled-cli-and-first-checks) before running these examples.

```sh
"$localweb" save --keep-running demo
"$localweb" save demo
"$localweb" sync status demo
"$localweb" restore demo --generation "<generation-id>"
```

## Archive local data with mismatched ownership

If ownership of the local DB no longer matches the registration, stop serving the site. In the dashboard, open the site details and click **Archive Local Data…**. Review which data will be archived and any reason a DB or account will be kept. Confirm with **Archive** and check the resulting location under the local root’s `backups/detached-*`. The operation preserves the shared site registration and saved generations.

From the CLI, review the dry run, then replace `<UUID>` with the displayed plan token to archive.

```sh
"$localweb" site archive-local --id demo --dry-run
"$localweb" site archive-local --id demo --yes --plan-token "<UUID>"
```

## Back up and share across Macs

Back up the entire data folder, including `htdocs/`, `config/`, `sites.json`, and both parts of saved generations in `db-dumps/`. Stop and save before copying. Keep local backups separately if needed. Restore by selecting the complete data folder and reviewing the generations before starting. The local root contains live DB files, sockets, runtime configuration, logs, and local backups. Keep it on each Mac outside synced storage.

Use offline availability or mirroring with a cloud provider such as Google Drive, Dropbox, OneDrive, or iCloud Drive. On the next Mac install the same required formulae, choose the existing data folder and match the site port, particularly for multisite. Before switching, stop and save on the first Mac, wait for sync on both Macs, check generation status, then start the site on the next Mac. Work on each site from one Mac at a time to reduce conflicts.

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
