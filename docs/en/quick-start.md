# Quick start

[日本語](../ja/quick-start.md) · [README](../../README.md) · [Detailed setup](setup.md)

## 1. Check your Mac

You need a Mac with Apple silicon and macOS 13 or later.

## 2. Get the app

Download the prebuilt app for Apple silicon Macs (arm64) as a ZIP from GitHub Releases. Extract the ZIP and move `Local Web Stack.app` to `/Applications/` or `~/Applications/`.

## 3. Install the required software

If Homebrew is not installed, follow the [official installation instructions](https://brew.sh/). Run these commands in Terminal:

```sh
brew install httpd mariadb@11.8
brew install php
```

- Creating or importing WordPress requires WP-CLI. Run `brew install wp-cli`.
- Importing from MAMP requires MySQL 8.0.46. See [migration requirements](mamp-migration.md#requirements-and-preparation).

See [Install dependencies and choose PHP](setup.md#install-dependencies-and-choose-php), [App requirements](setup.md#app-requirements), and [WordPress extraction memory](setup.md#wordpress-extraction-memory) for details.

## 4. Open the app and choose a data folder

Open `Local Web Stack.app` and click **Choose Data Folder…** on the dashboard. For one Mac, choose a local folder outside synced storage, such as `~/LocalWebData`. This folder is separate from the app location. The app initializes an empty folder.

If launch is blocked, see [Open the app](setup.md#open-the-app). For sharing and each Mac’s local environment, see [Data folder and local root](setup.md#data-folder-and-local-root).

The default local environment folder is `~/Documents/LocalWeb`. Leave it at the default for this quick start. [Folder settings](setup.md#switch-local-environment-folders)

## 5. Check the dashboard

After you choose the folder, setup is complete when the **Sites** list appears in place of **Choose Data Folder…**. Continue with the guide for your goal:

- [Static and PHP sites](sites.md)
- [Manual CMS installation](cms.md)
- [Create and delete WordPress sites](wordpress.md)
- [Migrate from MAMP](mamp-migration.md)

To build from source, see [Build and package](development.md#build-and-package).
