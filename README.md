# Local Web Stack

English · [日本語](README.ja.md)

I often test websites and WordPress plugins locally on my Mac. After trying several local development environments, I found that many of their features went unused in my workflow, so I built a tool that suited the way I work. Local Web Stack uses tools installed through Homebrew for the web server, PHP, and the database, which keeps the app itself simple.

Local Web Stack runs Apache, PHP-FPM, and MariaDB for local web development. Choose PHP for each site, create WordPress sites, and save database snapshots to use on one Mac or share across Macs.

## Data folder and local environment

Choose a data folder during setup. It holds site files (`htdocs/`), site registrations (`sites.json`), shared Apache and PHP settings (`config/`), and saved database generations (`db-dumps/`). To work across Macs, put this folder in synced storage.

Each Mac keeps its live database, logs, runtime settings, and backups in its local environment folder. This folder defaults to `~/Documents/LocalWeb` and should stay outside synced storage. In **Settings…** (⌘,), you can choose the data folder again or schedule a local environment folder switch for the next app launch, when the app can confirm that services have stopped. See [folder settings](docs/en/setup.md#data-folder-and-local-environment-folder-local-root) and [switching local environments](docs/en/setup.md#switch-local-environment-folders).

To resume a WordPress site on another Mac, use **Stop and Save** on the first Mac to save a database generation. Wait for sync on both Macs, then start the site on the other Mac. Sync carries the site files, registrations, shared settings, and saved database generations. With a valid shared history and a single latest generation, the app can restore a missing local database or advance a local copy with no unsaved changes. If the history has branched, review it and select a generation to restore. See [saving and restoring database generations](docs/en/data-and-sync.md#save-and-restore-database-generations).

```mermaid
flowchart LR
    subgraph M1["First Mac"]
        L1["Local environment folder<br/>Default: ~/Documents/LocalWeb<br/>Outside sync · stays on this Mac<br/>Live database, logs,<br/>runtime settings, backups"]
        D1["Data folder<br/>htdocs/ · sites.json<br/>config/ · db-dumps/"]
    end
    subgraph M2["Other Mac"]
        D2["Data folder<br/>Synced copy"]
        L2["Local environment folder<br/>Outside sync · stays on this Mac<br/>Live database, logs,<br/>runtime settings, backups"]
    end
    L1 -->|"Stop and Save:<br/>save a DB generation"| D1
    D1 <-->|"Synced storage"| D2
    D2 -->|"Start the site:<br/>restore a DB generation<br/>when eligible"| L2
```

## Requirements

A Mac with Apple silicon, macOS 13 or later, and Homebrew. A new setup uses Apache, MariaDB 11.8, and PHP-FPM. WordPress creation and MAMP imports require WP-CLI; MAMP imports also require MySQL 8.0.46. See [app requirements](docs/en/setup.md#app-requirements).

Start with Homebrew’s standard PHP formula (`brew install php`), then choose a series compatible with your site. [Installation details](docs/en/setup.md#install-dependencies-and-choose-php)

## Get the app

Download the prebuilt app for Apple silicon Macs (arm64) as a ZIP from GitHub Releases.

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
