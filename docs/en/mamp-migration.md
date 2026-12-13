# Migrate from MAMP

[日本語](../ja/mamp-migration.md) · [README](../../README.md)

## Requirements and preparation

Automatic import covers single-site WordPress. MAMP import uses the MySQL bundled with MAMP. The import process was tested using MAMP 7.6 for macOS. Results may vary depending on the MySQL configuration and the site. The site must be below the MAMP document root or in another folder. It cannot be the document root itself or contain a nested WordPress installation. For an existing network, see “Migrate an existing multisite network” below.

- Complete [setup](setup.md) for Local Web Stack. Install the PHP series your site supports and WP-CLI (`brew install wp-cli`).
- Stop MySQL in MAMP and leave it stopped throughout the import.
- Keep `wp-config.php` at the top level of the site folder. Use an unregistered site ID and a new or empty destination folder. Check that MariaDB has no database or account with the source database name.
- Use relative symlinks that resolve within the copied site. Import can temporarily stop Apache and MariaDB in the selected local root.

If your WordPress configuration or custom code switches DB connections, pause automatic import until you have verified the intended DB on an isolated copy.

Darwin Unix socket paths are limited to 103 UTF-8 bytes before the terminator. Keep the normalized local root at or below 86 bytes for MariaDB, 82 for PHP-FPM 8.3, or 57 for the MAMP trial restore. The default local root, `~/Documents/LocalWeb`, meets the trial-restore limit for usernames up to 31 bytes. Use a short local root outside synced storage if needed. Check `dumps-staging/check-*` and `migration/mamp-*` for failures. MySQL 8.0 extended support ended in April 2026. [Oracle support policy](https://www.oracle.com/us/support/library/lifetime-support-technology-069183.pdf)

## Import in the app

1. Open **Import MAMP…** in the dashboard. Stop MySQL in MAMP if it is running and click **Check Again**.
2. Choose the site after checking its folder, database, and multisite status. If it is missing, use **Choose Another Folder…**.
3. Enter the **Site ID**. Fill in **Display Name (optional)** if needed. Choose the **PHP Series**, then click **Import**. The name and destination folder default to the site ID.
4. Click **Open Site** on the completion screen to check the imported site. Then click **Stop and Save Database** in the site details to publish its first database generation to the data folder.

![Initial MAMP import form with no site selected](../screenshots/mamp-import-en.png)

*Check that MAMP MySQL is stopped, then select a site under **Detected WordPress Sites** or use **Choose Another Folder…**.*

If import fails, “MAMP import was stopped” shows the MySQL server version when detected, the failed step, and the reason. The importer works on a copy and leaves the source MAMP data unchanged. If a migration job is shown, check its records under `migration/mamp-*` in the local environment folder. If the copy failed to start, check `mysql.log` there if it was created.

Keep MAMP MySQL and Apache stopped after switching.

## Import with the CLI

```sh
"$localweb" migrate mamp-site --folder "/path/to/mamp/site" --id my-blog \
  --path blogs/my-blog --php 8.3 --name "My Blog"
```

`--path`, `--php`, and `--name` are optional. The path and name default to the site ID. Choose the PHP series compatible with the imported site. Use the [CLI setup](setup.md) and supply `--home` before the command when using another local root.

## What is copied and recorded

Local Web Stack copies the stopped MAMP database, temporarily starts the copy using the bundled MySQL that matches the MAMP settings, dumps it over a Unix socket with TCP disabled, then trial-restores into MariaDB and compares tables and row counts. The app copies site files, including dotfiles and uploads, preserves permissions and internal relative symlinks, and rewrites the copied `wp-config.php` to load connection settings from the local root. The original configuration stays in `backups/` in the local root. Before placing the copy under the data folder’s `htdocs/` and registering it as WordPress, the app moves configuration backups and version-control entries to the owner-only `excluded-configs/` directory in the migration job. Examples include hidden files beginning with `.wp-config` such as `.wp-config.php.svz`, other backups such as `wp-config.php.bak` and `#wp-config.php#`, and `.git`, `.svn`, and `.hg`. The final screen and `excluded-configs.json` list the excluded top-level names.

The app derives the old URL path from `home`. If the site path changes, it adjusts `RewriteBase` and the replacement targets of `RewriteRule` inside the WordPress block in `.htaccess`. It backs up the original in the local root’s `backups/` and records the changes and any warnings about old paths outside the block in `wp-htaccess.txt`. After importing the database and starting the site, the app uses WP-CLI to replace old URLs in tables with the site’s prefix, including URLs in Markdown links, CSS `url('old URL')`, and PHP serialized data. It preserves GUIDs. It checks `home` and `siteurl` and verifies HTTP 200 for the front page and one published permalink, when available. The URL replacement preserves sibling paths and avoids replacing already migrated URLs twice.

The GUI and the bundled CLI’s `localweb migrate mamp-site` use the same automatic import. Before dumping, the importer checks that the source `DB_NAME` and `DB_HOST` in `wp-config.php` match the selected MAMP database and its endpoint. The import also stops if DB constants are defined outside `wp-config.php`, if `WP_CONTENT_DIR` cannot be resolved or points outside the site, or if the source or copy has a `db.php` drop-in in the effective content directory. Before publishing and before each WP-CLI URL replacement, including the dry run, the importer verifies the database name, Unix socket, MariaDB data directory, and table prefix on WordPress’s actual connection. If a check fails, compare the reported values and review the four DB constants, `WP_CONTENT_DIR`, `$table_prefix`, `wp-content/db.php`, and `mu-plugins` as relevant.

On failure, check the reported phase and the available files under the local root’s `migration/mamp-*`: `site-import-error.txt`, the dump and `SHA256SUMS` in `original/`, `SCHEMA.md`, `*-differences.tsv`, `wp-htaccess.txt`, and `wp-search-replace-*.txt`. The importer attempts to clean up the destination registration, folder, DB, account, and local configuration it created. [Check and update WordPress](wordpress.md#check-and-update-wordpress)

## Run individual migration stages

```sh
"$localweb" migrate mamp-inspect
"$localweb" migrate mamp-dump --databases "<database-name>"
"$localweb" migrate mamp-compare --migration "<dump-job-dir>"
"$localweb" migrate mamp-import --migration "<compared-job-dir>" --site my-blog
```

For individual stages, copy the site folder, register it with the source database name, set its connection, start it, replace URLs, and check it separately. The source-tree helpers `scripts/migrate-wordpress-single.py`, `scripts/verify-stage2.py`, and `scripts/migrate-wordpress-multisite.py` check for DB drop-ins and verify the evaluated DB name and socket in WordPress. Before writing, they also compare the actual WordPress DB name, Unix socket, and MariaDB data directory with the expected local target. The stage 2 verifier is for standard configurations without custom connection switching. Later WP-CLI or HTTP writes can use separate connections, so they must meet the same conditions. Follow the [data guide](data-and-sync.md) for saving and working across Macs.

## Migrate an existing multisite network

The helper covers one existing subdirectory network on `localhost`, with main site and network ID 1 and table prefix `wp_`. It uses the site’s Apache rewrite rules, selected FPM, and the Unix-socket database connection from `LOCALWEB_SITE_CONFIG`. WordPress’s new-network screen restricts ports to 80 and 443. Validate the migrated network on an isolated copy, including each site’s front page, permalinks, admin pages, login redirects, and cookies. [WordPress network requirements](https://developer.wordpress.org/advanced-administration/multisite/prepare-network/) · [WordPress migration guide](https://developer.wordpress.org/advanced-administration/upgrade/migrating/)

## Back up and test in isolation

1. Verify the checksum and date of the source dump. If needed, copy the stopped MAMP data directory, dump and trial-restore with the staged commands above.
2. Back up `sites.json`, `wp-config.php`, `.htaccess`, local configuration, and the logical database dump outside synced storage. Record the list, timestamps, and SHA-256 of shared generations. Limit backup access to the owner because it contains credentials.
3. Copy the site and migration record to a separate data folder and local root. Test browsing and login with the themes and plugins enabled for each intended PHP series. Recheck the recorded shared state before making changes to shared data. Stop if another Mac changed it.

## Register and replace URLs

Run from the source tree. Use `localweb` for the bundled CLI, `runtime` for the isolated local root, `migration` for the schema-compared migration record, `record` for an empty owner-only directory, and `site_id` and `db_name` for the target registration and source DB. The example uses the site ID as the directory name and PHP 8.3 for an existing compatible installation. Stop Apache first.

```sh
"$localweb" --home "$runtime" site add --id "$site_id" --path "$site_id" \
  --kind wordpress --php 8.3 --db-name "$db_name" --multisite-domain localhost:18080
"$localweb" --home "$runtime" site check-htaccess --id "$site_id"
python3 -B scripts/migrate-wordpress-multisite.py configure --cli "$localweb" --home "$runtime" --record "$record" --migration "$migration" --site "$site_id"
"$localweb" --home "$runtime" migrate mamp-import --site "$site_id" --migration "$migration" --keep-database-running
python3 -B scripts/migrate-wordpress-multisite.py inspect --cli "$localweb" --home "$runtime" --record "$record" --migration "$migration" --site "$site_id"
python3 -B scripts/migrate-wordpress-multisite.py plan --cli "$localweb" --home "$runtime" --record "$record" --migration "$migration" --site "$site_id"
```

`configure` keeps the original config in local `backups/` and makes the copy load the local DB constants. Review the per-column counts in `search-replace-plan.json`. WP-CLI handles serialized values and updates URLs and domain columns in `wp_site` and `wp_blogs`. `apply` recomputes the plan and checks counts, then verifies network and site URLs and GUIDs before updating the network domain in the config. [wp search-replace](https://developer.wordpress.org/cli/commands/search-replace/)

```sh
python3 -B scripts/migrate-wordpress-multisite.py apply --cli "$localweb" --home "$runtime" --record "$record" --migration "$migration" --site "$site_id"
"$localweb" --home "$runtime" start "$site_id"
"$localweb" --home "$runtime" status --check-pages
# Check the network over HTTP before saving the first generation
"$localweb" --home "$runtime" save "$site_id"
"$localweb" --home "$runtime" stop
```

Match the site port on every Mac to `multisiteDomain`. Change the port in Settings (⌘,) or with `ports` while Apache is stopped. If the port differs, the app marks the site **Needs review** and stops serving the network.

## Recover a multisite migration

1. Pause work on the other Macs, stop services with the isolated CLI, and check shared changes. Keep both records if they conflict.
2. To undo the migration, restore backed-up `sites.json` and `wp-config.php` and move the new multisite generations outside synced storage. Compare the other generations against the backup list and hashes.
3. If URL replacement fails partway through, restart from the original dump in a separate local root and test copy. To restore a previous complete generation, use `restore <site> --generation <id>` with a verified generation.
