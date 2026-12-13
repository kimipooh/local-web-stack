# Back up and restore a site

[日本語](../ja/backup.md) · [README](../../README.md) · [Database generations and working across Macs](data-and-sync.md)

| Goal | Operation | What happens |
| --- | --- | --- |
| Carry daily database changes between Macs | **Stop and Save Database** or `save demo` | Saves database changes under `db-dumps/demo/` in the data folder. Site files are separate. |
| Keep a snapshot before editing a site | `site-backup create` | Saves a generation under `backups/full/` in this Mac’s local environment folder (local root) by default. |
| Take a single file to an SSD | `create --output` for a new generation or `export` for an existing one | Writes the specified file and keeps the vault generation. |
| Create a separate site from a file | `import --from` | Adds a new registration at an unused location, including on another Mac. |
| Return the original site to an earlier state | `restore --generation` under `site-backup` | Replaces shared files and the local site database on the original Mac. |

**Full backups are unencrypted.** Keep the vault and exported files on trusted media with restricted access. They can contain keys and salts from `wp-config.php`, user data and password hashes from the database, and secrets from the site’s `.env`. Checksums cannot authenticate the author. Import only files you trust.

## Run the bundled CLI in Terminal

Complete [setup](setup.md), then run the following in Terminal. No PATH change is required. If the app is elsewhere, drag it from Finder into Terminal to see its actual path. Replace the part through `.app` and keep the quotes around the path.

```sh
localweb="/Applications/Local Web Stack.app/Contents/MacOS/localweb"
"$localweb" site-backup --help
```

Use the same Terminal session below. Replace `demo` with a registered site ID. Full backups are managed through the CLI. Capture may briefly pause the site. Stop writes from other Macs and external tools too.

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

`vault` gives the absolute path to the vault and `archivePath` gives the absolute path to the internal file just created. Check the site, date and purpose in `generations`. After `read` below, paste the chosen `generation` UUID without quotes and press Return. `verify` (also called `check`) reads and checks the entire archive.

```sh
read -r g
"$localweb" site-backup verify --generation "$g"
```

For a shared vault, set `data` to your actual data folder and choose a new name or an empty, private directory. The vault requires owner-only permissions. Repeat the same options for each operation on that vault. `--allow-shared-vault` cannot guarantee sync completion. Avoid concurrent operations on different Macs.

```sh
data="$HOME/Web Data"
"$localweb" site-backup create --site demo --vault "$data/private-vault" --allow-shared-vault
"$localweb" site-backup list --vault "$data/private-vault" --allow-shared-vault
```

## Write a portable file

Give `--output` a path including the file name. Create the parent directory first. Relative paths start in the current directory (the import option `--path` is relative to `htdocs`). No extension is added. Existing files, links and directories are refused. Choose a location outside the vault, local root, `htdocs` (including the site), shared `db-dumps` and shared `config`.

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

## Import as a new site

This example copies a site registered as a folder on the same Mac. Choose an unused site ID, path relative to `htdocs` and database name. Omit `--schema` for a site without a database.

For a single-file PHP site, specify a file directly under `htdocs`, such as `--path demo_copy.php`, in both the preview and confirmation commands. WordPress multisite requires the original localhost port and path. You cannot copy it to a different path or port.

Preview the plan first. Omitting both `--dry-run` and `--confirm` also gives a preview.

```sh
"$localweb" site-backup import --from "$file" --site demo_copy --path demo_copy --schema lw_demo_copy --dry-run
```

Review `registry`, `destination`, `schema`, `url` and `conflicts`. Change any conflicting values and preview again. Once the plan is clear, confirm with the same values.

```sh
"$localweb" site-backup import --from "$file" --site demo_copy --path demo_copy --schema lw_demo_copy --confirm
```

**On another Mac**, you only need the exported file. Complete setup, set `localweb` and `file`, then run `verify --from` and the import steps above. Omit all three overrides if the original ID, path and database name are free. Import always adds a new site. There is no vault-only import.

Restoring an existing site on another Mac is unsupported. Restore checks the creation ID, registration, managed folder identity and database ownership. A synced folder with the same name has a different identity, and a new import gets a new creation ID. For routine handoffs, use [shared database generations](data-and-sync.md).

## Restore the original site

Stop the site on every Mac, let sync finish and resolve conflicts. Double-check the original site and generation before proceeding. **Restore replaces current site files and the site database.** Shared files propagate to other Macs. The next database save publishes the restored contents.

```sh
"$localweb" site-backup restore --site demo --generation "$g" --confirm-shared-files
```

Restore first captures a full generation with `purpose` set to `pre-restore` and reports its ID in `beforeGeneration`. `restore --from FILE` is unsupported. Recovery records depend on the vault and its generations.

After an interruption, use the original Mac and vault. **Choose either resume or rollback.** Omit `--generation`. To continue the restore, run the following.

```sh
"$localweb" site-backup restore --site demo --resume --confirm-shared-files
```

To return to the state before restoration, use this command instead.

```sh
"$localweb" site-backup restore --site demo --rollback --confirm-shared-files
```

## Retention and failures

- Shared dump pruning is off by default. When enabled it targets seven generations by default. Each Mac normally keeps two ordinary pre-restore database backups. [Protection and deferral rules](data-and-sync.md#dump-and-pre-restore-backup-retention) apply. Full generations are outside these limits and are never pruned automatically.
- Under `site-backup`, `pin` / `unpin` protect or release one generation. `freeze` / `unfreeze` cover all generations with the same site ID and creation ID. A full restore freezes that group. Select the target with `--generation "$g"`. `site-backup delete --generation "$g"` removes an unprotected generation without prompting. Verify another copy first.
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
