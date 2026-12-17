# Install and set up

[日本語](../ja/setup.md) · [README](../../README.md)

<a name="get-and-open-the-app"></a>

## Get and move the app

Download the prebuilt app for Apple silicon Macs (arm64) as a ZIP from GitHub Releases. Extract the ZIP and move `Local Web Stack.app` to the Applications folder (`/Applications/`) or the Applications folder in your home directory (`~/Applications/`).

To build and package the app from source, see the [development guide](development.md).

## Requirements for Local Web Stack 1.3.0

Use an Apple silicon Mac with macOS 13 or later and [Homebrew](https://brew.sh/). For a fresh setup, install Apache, MariaDB 11.8, and standard PHP with the commands below. Run `brew install wp-cli` for WordPress creation or MAMP import. Homebrew also installs standard `php` as a dependency of `wp-cli`.

```sh
brew install httpd mariadb@11.8
brew install php
```

### Apache and MariaDB

- **Apache** uses Homebrew’s standard `httpd` at `opt/httpd/bin/httpd` under the Homebrew prefix. The app leaves the patch version unpinned and has no version selector for Apache. Run `brew upgrade httpd` to update it. Compatibility with untested future releases is unverified.
- **MariaDB** uses `mariadb@11.8` for sites that use a database. Run `brew upgrade mariadb@11.8` for patch updates within the 11.8 series. Installing another series, such as 12, leaves the app on 11.8. Switching series requires app changes and migration testing with existing databases and SQL dumps.

### Choose and update PHP series

The app scans Homebrew’s `opt/` directory for `php` and `php@<major>.<minor>` (for example, `php@8.2`, `php@8.3`, `php@8.4`, `php@8.5`, and `php@8.6`). It identifies the series from the major and minor version reported by the executable PHP CLI. To serve a site, PHP-FPM must report the same full version as the CLI. WordPress creation uses WP-CLI and the selected series’ PHP CLI.

Use Homebrew to install or update the series that suits your site and CMS. For standard PHP, run `brew upgrade php` to update it. To use the 8.5 series alongside it, for example, run `brew install php@8.5` and update it with `brew upgrade php@8.5`. Click **Redetect PHP** in the dashboard as needed, then choose a detected series with working FPM for each site under **PHP Series** in **Add Site…** or in the site details. You can also pass `--php` to the bundled CLI. If you omit the series when creating a site, the app prefers 8.6 if it can serve sites, then falls back to the newest series that can. [Site creation example](sites.md#create-and-start-a-site)

### MySQL for MAMP imports

MAMP import uses the MySQL bundled with MAMP. Import has previously been tried with MAMP 7.6 for macOS. Results depend on the MySQL configuration and the site. The importer starts a copy of the source database temporarily with the matching bundled MySQL and creates an SQL dump for MariaDB. The `mysql@8.4` entry in **Diagnostics** and `localweb doctor` reports Homebrew installation status for diagnostics. [MAMP migration requirements and preparation](mamp-migration.md#requirements-and-preparation)

## Open the app

Open `Local Web Stack.app` after installing the dependencies.

The distributed app is ad-hoc signed and has not been notarized by Apple. If macOS blocks the first launch, verify the download source and follow [Apple’s instructions](https://support.apple.com/en-us/102445). Choose **System Settings → Privacy & Security → Open Anyway** if available.

The app starts its own services.

## Official PHP and WordPress compatibility

PHP 8.6 receives active support through 2028-12-31 and critical security support through 2030-12-31. PHP 8.5 receives active support through 2027-12-31 and critical security support through 2029-12-31. PHP 8.2 security support ends on 2026-12-31. [PHP support dates](https://www.php.net/supported-versions.php)

The WordPress Core compatibility table marks PHP 8.5 as **Y** for WordPress 6.9, 7.0, and 7.1. PHP 8.5 was introduced with “beta support” in WordPress 6.9. The Core team retired that label in May 2026. As of 2026-11-28, the table does not list PHP 8.6. Check themes and plugins separately. [WordPress compatibility table](https://make.wordpress.org/core/handbook/references/php-compatibility-and-wordpress-versions/)

## WordPress extraction memory

WP-CLI can exhaust PHP CLI’s 128M `memory_limit` while extracting WordPress.

Check the selected series’ main file and limit with additional ini scanning disabled, as the app does. The commands below use standard `php`. For another series, replace `php` after `--prefix` in both commands with its formula, such as `php@8.5`.

```sh
PHP_INI_SCAN_DIR= "$(brew --prefix php)/bin/php" --ini
PHP_INI_SCAN_DIR= "$(brew --prefix php)/bin/php" -r 'echo ini_get("memory_limit"), PHP_EOL;'
```

Before creating WordPress, set `memory_limit` to `256M` or higher in the main file shown under **Loaded Configuration File**, then run the limit check again. The app’s WP-CLI skips both `conf.d` and shared `config/php.ini`. Changing the main file also affects other PHP CLI and PHP-FPM processes using that series on this Mac. Local Web Stack’s PHP-FPM loads shared `config/php.ini` later.

If creation has already failed, follow [Retry after a failed creation](wordpress.md#retry-after-a-failed-creation).

<a name="data-folder-and-local-root"></a>

## Database administration

Install phpMyAdmin with `brew install phpmyadmin`. After installing PHP-FPM, choose Redetect PHP, then select the series under Details in DB Administration. [Database administration](sites.md#db-admin)

phpMyAdmin 5.2.3 officially requires PHP 7.2.5 or later. Its release notes list fixes for some PHP 8.4 and 8.5 deprecation warnings. [Official requirements](https://docs.phpmyadmin.net/en/release_5_2_3/require.html) · [Release notes](https://www.phpmyadmin.net/news/2025/10/8/phpmyadmin-523-is-released/)

When you quit from the app menu or press ⌘Q, the app shows **Preparing to quit…** at the top, or **Preparing to save databases…** if there are databases to save. When saving begins, it changes to **Saving databases…**, with the site name when available. If no database needs saving, the app proceeds to stop services.

## Data folder and local environment folder (local root)

Click **Choose Data Folder…** in the dashboard, or choose **Local Web Stack → Settings…** (⌘,) and click **Choose Folder…**. The app initializes an empty folder. The CLI takes this same folder as `--shared-root` in `init`. It holds site files in `htdocs/`, shared Apache and PHP configuration in `config/`, site registrations in `sites.json`, and saved database generations in `db-dumps/`.

For one Mac, choose a local folder outside synced storage. The dashboard lists the sites registered in the selected folder. For shared folders and switching Macs, see [Data sharing and sync](data-and-sync.md).

Each Mac’s **Local Environment Folder** (local root) contains the live database, logs, sockets, runtime settings, and backups. Its default location is `~/Documents/LocalWeb`. Keep it outside synced storage. If the app says the Unix socket path is too long, choose a local environment folder with a shorter path and try again.

![Settings showing data and local environment folders](../screenshots/settings-en.png)

*Choose the data folder and the **Local Environment Folder** in Settings.*

### Switch local environment folders

1. Choose **Local Web Stack → Settings…** (⌘,) or click **Settings** in the dashboard. Click **Choose Local Environment Folder…** and select an empty folder or an existing local environment. Use a short, writable path separate from the data folder.
2. Check **Current folder** and **Folder to use on next launch**. Click **Cancel Pending Switch** if you want to keep the current folder.
3. Quit normally to save databases and stop services. When you reopen the app, the switch stays pending and the app explains why if services are still running (for example, because the CLI or another instance started them) or the app cannot verify that they have stopped.

If you select an empty folder, choose a data folder again after restarting. For shared sites, start from saved database generations. An existing environment uses its own data folder setting from `config/local.json` (`sharedRoot`). Databases, settings, logs, and backups stay in their original folders. To return, select the previous environment and reopen the app.

### Folder selection order

- GUI: `LOCALWEB_HOME`, the last setting applied at GUI startup, then `~/Documents/LocalWeb`.
- CLI: `--home <dir>` before the command, `LOCALWEB_HOME`, the last setting applied at GUI startup, then `~/Documents/LocalWeb`. A pending switch applies only when the GUI completes it on launch.

To open the GUI with a temporary override, use the following command. `LOCALWEB_HOME` disables switching in Settings for that launch.

```sh
open -n --env LOCALWEB_HOME="/path/to/local-runtime" "/path/to/Local Web Stack.app"
```

Use `-n` to open a new instance because `--env` does not apply to an app that is already running.

## Language, help, and diagnostics

Use **Check Required Software…** and **Diagnostics** to check your setup. The Services panel displays the Apache and MariaDB versions the app uses on this Mac. The default site port is `18080` and the health check port is `18079`. Add an [empty PHP site](sites.md#create-and-start-a-site) and open its URL to check the first run.

Set the site and health ports in Settings (⌘,), then click **Apply Ports** while Apache is stopped.

Settings shows the counts and sizes of shared dumps and this Mac’s pre-restore backups. See [dump and backup retention](data-and-sync.md#dump-and-pre-restore-backup-retention).

Open the offline HTML guide from **Help** in the dashboard or **Local Web Stack Help** (⌘?) in the Help menu. The guide includes step-by-step instructions and a diagram of the shared and per-Mac folders. **About Local Web Stack** shows the version, build number, and author.

The app uses the first supported macOS preferred language, English or Japanese, and falls back to English. To set the language for the app and its help, add Local Web Stack under **System Settings → General → Language & Region → Applications**, choose a language, then reopen the app.

**Check Required Software…** lists Homebrew, Apache, MariaDB, and PHP series used by sites or Apache + PHP mode. It reads local Homebrew tags and formula metadata and shows comparable updates. Check WP-CLI, WordPress, MAMP, and security advisories separately. If the metadata is stale, run `brew update` and reopen the check. Use the upgrade command shown for each formula you want to update.

## Bundled CLI and first checks

The CLI follows macOS preferred languages. Diagnostic messages in `status --json` always use Japanese. See [folder selection order](#folder-selection-order) for CLI overrides. Set `localweb` to the installed binary in each Terminal session. Change the HTTP and health ports only while Apache is stopped. Do not start a separate Homebrew service for the app.

```sh
localweb="/path/to/Local Web Stack.app/Contents/MacOS/localweb"
"$localweb" --help
"$localweb" --version
"$localweb" init --shared-root /path/to/shared
"$localweb" ports --site 18080 --health 18079
"$localweb" doctor
"$localweb" php list --reload
```

## Replace the app

**While a site deletion or same-name site resolution is interrupted, do not downgrade the app or CLI or use an older version to manage the vault.** Version 1.2.0 cannot resume a deletion recorded by this version if it drops a dedicated database, has a pending dump, concerns a single PHP file or includes a full backup. Older versions may also miss a conflict resolution record or let you unpin or delete a generation needed for recovery. Follow the recovery steps shown in the same version before replacing the app.

Choose **Stop** or **Stop and Save Database** under **Start and Stop**, then quit. Extract the new ZIP and replace `Local Web Stack.app` in `/Applications/` or `~/Applications/`, then open the new copy. Keep the data folder and per-Mac local root in place. If you use `LOCALWEB_HOME`, launch with the same path.

## Troubleshooting

- To move the data folder, stop services on this Mac. Move the entire folder, including `htdocs` and `sites.json`. If the folder is shared, wait for the move to sync. Verify the original path is gone, then open **Local Web Stack → Settings…** (⌘,) and click **Choose Folder…** or `localweb init --shared-root "<new folder>"`. Check the site list before starting services.
- If a service shows **Startup Failed**, check the error and logs. If the port is in use, identify the process and choose a free port after stopping Apache.
- If the service is running and a site shows **Needs review**, check its HTTP status, the PHP version it actually uses, and PHP requirements of its plugins.
- If `.htaccess` uses `php_value` or `php_flag`, review the values and move the settings to a PHP-FPM-compatible location such as `.user.ini` before starting.
- If a generation cannot be restored, check free space and the database series in **Diagnostics**, then review history errors and synchronization status.
