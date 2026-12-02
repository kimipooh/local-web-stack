# Local Web Stack

English · [日本語](README.ja.md)

I often test websites and WordPress plugins locally on my Mac. After trying several local development environments, I found that many of their features went unused in my workflow, so I built a tool that suited the way I work. Local Web Stack uses tools installed through Homebrew for the web server, PHP, and the database, which keeps the app itself simple.

Local Web Stack runs Apache, PHP-FPM, and MariaDB for local web development. Choose PHP for each site, create WordPress sites, and save database snapshots to use on one Mac or share across Macs.

## Screenshots

![Dashboard showing service status, the site list, and the PHP series for WordPress Demo](docs/screenshots/dashboard-en.png)

*Check which sites are running, stop the selected site, or choose its PHP series. See [Static and PHP sites](docs/en/sites.md).*

![Add Site form with WordPress selected, showing the PHP series and administrator fields](docs/screenshots/add-site-en.png)

*Choose a PHP series and enter the administrator details for a new WordPress site. See [Create and start a site](docs/en/sites.md#create-and-start-a-site) and [Create WordPress](docs/en/wordpress.md#create-wordpress).*

![Settings showing the data folder and local environment folder](docs/screenshots/settings-en.png)

*Choose the data folder and the local environment folder. See [folder settings](docs/en/setup.md#data-folder-and-local-environment-folder-local-root).*

## Data folder and local environment

Choose a data folder during setup. It holds site files (`htdocs/`), site registrations (`sites.json`), shared Apache and PHP settings (`config/`), and saved database generations (`db-dumps/`). To work across Macs, put this folder in synced storage.

Each Mac keeps its live MariaDB database, logs, runtime settings, and backups in its local environment folder. This folder defaults to `~/Documents/LocalWeb` and should stay outside synced storage. In **Settings…** (⌘,), you can choose the data folder again or schedule a local environment folder switch for the next app launch, when the app can confirm that services have stopped. See [folder settings](docs/en/setup.md#data-folder-and-local-environment-folder-local-root) and [switching local environments](docs/en/setup.md#switch-local-environment-folders).

To resume a WordPress site on another Mac, click the dashboard’s top **Stop** or quit normally and check the save result. A DB that matches a saved generation does not create a new generation. If a newer shared generation is visible and the local DB has changed or cannot be compared, the save result shows the local backup path and says the site was not saved to shared storage. After confirming sync on both Macs in your sync app, use the usual **Start** on the next Mac. When the conditions are met, the app backs up the local DB, starts from the latest shared generation, and shows the generation and backup path. If the history has branched, selecting or starting the affected site opens its generation chooser when the history is ready for review. See [saving and restoring database generations](docs/en/data-and-sync.md#save-and-restore-database-generations).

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

Use an Apple silicon Mac with macOS 13 or later and Homebrew. A new setup uses Apache, MariaDB 11.8, and PHP-FPM. WordPress creation and MAMP imports use WP-CLI. MAMP import uses the MySQL bundled with MAMP. The import process was tested using MAMP 7.6 for macOS. Results may vary depending on the MySQL configuration and the site. See the [requirements for Local Web Stack 1.0.0](docs/en/setup.md#requirements-for-local-web-stack-100) for software series and update instructions.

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
| [Create and delete WordPress sites](docs/en/wordpress.md) | WordPress site creation, registration, updates, and deletion. |
| [Migrate from MAMP](docs/en/mamp-migration.md) | Single-site imports and existing network migrations. |
| [Save, restore, and share data](docs/en/data-and-sync.md) | Database generation backups and restores, and working across Macs. |
| [Build, test, and package](docs/en/development.md) | Source builds, app packaging, and verification. |

## Development

Local Web Stack was developed with assistance from Anthropic’s Claude Code and OpenAI’s Codex and ChatGPT.

## Copyright and license

Copyright © 2026 Kimiya Kitani

Licensed under the [MIT License](LICENSE).
