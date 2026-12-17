# Local Web Stack

English · [日本語](README.ja.md)

I often test websites and WordPress plugins locally on my Mac. After trying several local development environments, I found that many of their features went unused in my workflow, so I built a tool that suited the way I work. Local Web Stack uses tools installed through Homebrew for the web server, PHP, and the database, which keeps the app itself simple.

Use Apache, PHP-FPM, and MariaDB to run static sites, PHP sites, and WordPress single sites or multisite networks. Choose PHP for each site, import WordPress from MAMP, and save and restore database generations or create [full site backups](docs/en/backup.md) in the app or bundled CLI. Click a service tile to see its status, version, and logs.

Static sites use Apache alone. PHP sites registered without a database use Apache and the selected PHP-FPM series. Neither requires or starts MariaDB.

The dashboard tracks Apache, MariaDB and each PHP-FPM series as they start or stop. To work without registering a site, select **Apache Only** or **Apache + PHP**. Use **Open Folder** to see the `htdocs` directory in Finder. After startup, **Open in Browser** opens the displayed URL.

## Keep a full copy of a site

**Stop and Save Database** saves daily database changes. For files, registration and any managed database, open **Site Backups…** in site details. You can restore the original site there or use **Duplicate Site…** in site details for testing.

The app makes a protected full backup by default before deleting a site. Without one, you may lose the files needed to rebuild it. Open **Back Up and Restore…** from the app menu or main window, even with an empty site list. Choose [Restore as Another Site…](docs/en/backup.md#bring-back-a-deleted-site-or-restore-a-separate-copy) to bring back a deleted site. [If the app quits unexpectedly while creating a copy](docs/en/backup.md#if-the-app-quits-unexpectedly-while-creating-a-copy)

To move between Macs, export a `.lws` file and use **Import from Backup File…** in the same window on the other Mac. Check connections before starting the copy. Keep backups private. They are unencrypted and can contain passwords, personal data and keys from `wp-config.php`.

## Database administration

DB Administration shows the status of MariaDB. Use **Start MariaDB**, **Stop MariaDB**, **Open phpMyAdmin**, and **Close phpMyAdmin** without selecting a site first. A disabled action’s tooltip and **Details…** explain why the action is unavailable. Details also shows phpMyAdmin status, active database users, the last check time, connection details, and PHP settings. **Check status** refreshes this information and removes administration grants for deleted sites.

Open phpMyAdmin starts MariaDB if needed and uses a localhost port in the range 40000–40799. Close phpMyAdmin leaves MariaDB running. If Stop MariaDB lists active users, close phpMyAdmin or stop the listed sites and retry.

For first-time setup, install phpMyAdmin with `brew install phpmyadmin`. Start MariaDB and open **Details… → DB Administration Settings…**, or open **Settings…** and scroll to **DB Administration**. Enter the new password twice and choose **Set password**. Use this section to change the password and select the PHP series for phpMyAdmin on this Mac.

Sign in as `_lws_db_admin` with the password you set. The account can administer the databases of registered sites. **Configured** means the account was verified on the running database. **Setup recorded (unverified)** means this Mac has a setup record and verification is pending.

[DB administration guide](docs/en/sites.md#db-admin)

Views, triggers, routines and events created in phpMyAdmin as `_lws_db_admin`, including imported SQL without an explicit definer, inherit the administration account as definer. If the regular site database user could not restore them, saving stops and identifies the object types and names. The previous generation and the unsaved marker remain. Change each definer to the site database user in phpMyAdmin, then save again.

Changes made through DB Administration to a stopped site count as unsaved. The next start retains those changes even when a newer shared generation exists.

When you quit from the app menu or press ⌘Q, the app shows **Preparing to quit…** at the top, or **Preparing to save databases…** if there are databases to save. When saving begins, it changes to **Saving databases…**, with the site name when available. If no database needs saving, the app proceeds to stop services.

## Screenshots

![Dashboard showing service status, the site list, and the PHP series for WordPress Demo](docs/screenshots/dashboard-en.png)

*Check which sites are running, stop the selected site, or choose its PHP series. See [Static and PHP sites](docs/en/sites.md). Starting a WordPress site starts Apache, the selected PHP-FPM series and MariaDB. Check each service’s status on its tile.*

![Add Site form with WordPress selected, showing the PHP series and administrator fields](docs/screenshots/add-site-en.png)

*Choose a PHP series and enter the administrator details for a new WordPress site. See [Create and start a site](docs/en/sites.md#create-and-start-a-site) and [Create WordPress](docs/en/wordpress.md#create-wordpress).*

![Settings showing the data folder and local environment folder](docs/screenshots/settings-en.png)

*Choose the data folder and the local environment folder. See [folder settings](docs/en/setup.md#data-folder-and-local-environment-folder-local-root).*

## Data folder and local environment

Choose a data folder during setup. It holds site files (`htdocs/`), site registrations (`sites.json`), shared Apache and PHP settings (`config/`), and saved database generations (`db-dumps/`). To work across Macs, put this folder in synced storage.

Each Mac keeps its live MariaDB database, logs, runtime settings, and default full backup vault in its local environment folder. This folder defaults to `~/Documents/LocalWeb` and should stay outside synced storage. In **Settings…** (⌘,), you can choose the data folder again or schedule a local environment folder switch for the next app launch, when the app can confirm that services have stopped. See [folder settings](docs/en/setup.md#data-folder-and-local-environment-folder-local-root) and [switching local environments](docs/en/setup.md#switch-local-environment-folders).

To resume a WordPress site on another Mac, click **Stop and Save Database** under **Start and Stop** or quit normally and check the save result. If the database matches a verifiable saved generation, no new generation is created unless the save needs to record a branch choice. If a newer shared generation is visible and the local DB has changed or cannot be compared, the save result shows the local backup path and says the site was not saved to shared storage. After confirming sync on both Macs in your sync app, select the site and use its named **Start** button on the next Mac. When the conditions are met, the app backs up the local DB, starts from the latest shared generation, and shows the generation and backup path. If the history has branched, selecting or starting the affected site opens its generation chooser when the history is ready for review. See [saving and restoring database generations](docs/en/data-and-sync.md#save-and-restore-database-generations).

If another Mac reuses a site ID, sync updates the registration but leaves the earlier database on this Mac. Follow [Check same-name site data](docs/en/data-and-sync.md#check-same-name-site-data). If unsure, archive the earlier database. Its SQL stays under [Archived data (this Mac)](docs/en/backup.md#manage-archived-data) and cannot restore site files.

If you delete and recreate a site with the same ID, regenerating the Apache configuration does not bring it back online. Start it explicitly, even for a static or PHP site without a database.

```mermaid
flowchart LR
    subgraph M1["First Mac"]
        L1["Local environment folder<br/>Default: ~/Documents/LocalWeb<br/>Outside sync · stays on this Mac<br/>Live MariaDB database, logs,<br/>runtime settings, backups"]
        D1["Data folder<br/>htdocs/ · sites.json<br/>config/ · db-dumps/"]
    end
    subgraph M2["Other Mac"]
        D2["Data folder<br/>Synced copy"]
        L2["Local environment folder<br/>Outside sync · stays on this Mac<br/>Live MariaDB database, logs,<br/>runtime settings, backups"]
    end
    L1 -->|"Stop or normal quit:<br/>save databases"| D1
    D1 <-->|"Check sync completion"| D2
    D2 -->|"Start the site:<br/>restore a DB generation<br/>when eligible"| L2
```

## Requirements

Use an Apple silicon Mac with macOS 13 or later and Homebrew. A new setup uses Apache, MariaDB 11.8, and PHP-FPM. WordPress creation and MAMP imports use WP-CLI. MAMP import uses the MySQL bundled with MAMP. Import has previously been tried with MAMP 7.6 for macOS. Results depend on the MySQL configuration and the site. See the [requirements for Local Web Stack 1.3.0](docs/en/setup.md#requirements-for-local-web-stack-130) for software series and update instructions.

## Get the app

Download the prebuilt app for Apple silicon Macs (arm64) as a ZIP from GitHub Releases. The app is ad-hoc signed and distributed without Apple notarization. If macOS blocks your first launch, see [Open the app](docs/en/setup.md#open-the-app).

Follow the [quick start](docs/en/quick-start.md) to set up the app.

To build from source, see the [development guide](docs/en/development.md).

## Guides

| Guide | What it covers |
| --- | --- |
| [Quick start](docs/en/quick-start.md) | Install the app and complete initial setup. |
| [Install and set up](docs/en/setup.md) | Dependencies, first launch, and [app replacement](docs/en/setup.md#replace-the-app). |
| [Static and PHP sites](docs/en/sites.md) | Site creation and registration, PHP switching, and htdocs serving. |
| [Manual CMS installation](docs/en/cms.md) | Empty PHP site setup and CMS installation. |
| [Create and delete WordPress sites](docs/en/wordpress.md) | Create, register, update, and delete sites. Optionally move a verified WordPress folder to the Trash. |
| [Migrate from MAMP](docs/en/mamp-migration.md) | Single-site imports and existing network migrations. |
| [Save, restore, and share data](docs/en/data-and-sync.md) | Database generation backups and restores, and working across Macs. |
| [Backup guide](docs/en/backup.md) | Back up, restore, move or duplicate a site in the app. Includes CLI examples such as `site-backup create --output`. |
| [Build, test, and package](docs/en/development.md) | Source builds, app packaging, and verification. |

## Development

Local Web Stack was developed with assistance from Anthropic’s Claude Code and OpenAI’s Codex and ChatGPT.

## Copyright and license

Copyright © 2026 Kimiya Kitani

Licensed under the [MIT License](LICENSE).
