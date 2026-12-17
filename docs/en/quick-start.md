# Quick start

[日本語](../ja/quick-start.md) · [README](../../README.md) · [Detailed setup](setup.md)

## 1. Check your Mac

You need a Mac with Apple silicon and macOS 13 or later.

## 2. Get the app

Download the prebuilt app for Apple silicon Macs (arm64) as a ZIP from GitHub Releases. Extract the ZIP and move `Local Web Stack.app` to `/Applications/` or `~/Applications/`. The distributed app is ad-hoc signed and has not been notarized by Apple. macOS may block its first launch.

## 3. Install the required software

If Homebrew is not installed, follow the [official installation instructions](https://brew.sh/). Run these commands in Terminal:

```sh
brew install httpd mariadb@11.8
brew install php
```

- Creating or importing WordPress requires WP-CLI. Run `brew install wp-cli`.
- MAMP import uses the MySQL bundled with MAMP. Import has previously been tried with MAMP 7.6 for macOS. Results depend on the MySQL configuration and the site. See [migration requirements](mamp-migration.md#requirements-and-preparation).

See the [requirements for Local Web Stack 1.3.0](setup.md#requirements-for-local-web-stack-130) and the [WordPress extraction memory instructions](setup.md#wordpress-extraction-memory) for details.

## 4. Open the app and choose a data folder

Open `Local Web Stack.app` and click **Choose Data Folder…** on the dashboard. For one Mac, choose a local folder outside synced storage, such as `~/LocalWebData`. This folder is separate from the app location. The app initializes an empty folder.

![First launch dashboard prompting for a data folder](../screenshots/first-launch-en.png)

*Click **Choose Data Folder…** to set the data folder for this Mac.*

If launch is blocked, verify the download source and follow the Apple guidance in [Open the app](setup.md#open-the-app). For sharing and each Mac’s local environment, see [Data folder and local root](setup.md#data-folder-and-local-environment-folder-local-root).

The default local environment folder is `~/Documents/LocalWeb`. Leave it at the default for this quick start. [Folder settings](setup.md#switch-local-environment-folders)

## 5. Check the dashboard

After you choose the folder, setup is complete when the **Sites** list appears in place of **Choose Data Folder…**. Continue with the guide for your goal:

- [Static and PHP sites](sites.md)
- [Manual CMS installation](cms.md)
- [Create and delete WordPress sites](wordpress.md)
- [Migrate from MAMP](mamp-migration.md)
- [Import a full backup or duplicate a site](backup.md)

![Dashboard showing services and the Sites list](../screenshots/dashboard-en.png)

*After setup, check that the **Sites** list appears on the dashboard. Starting a WordPress site starts Apache, the selected PHP-FPM series and MariaDB. Check each service’s status on its tile.*

On the original Mac, click **Stop and Save Database** under **Start and Stop** or quit normally and check the save result. If the database matches a verifiable saved generation, no new generation is created unless the save needs to record a branch choice. If the save result says the site was not saved to shared storage, check the local backup path. Confirm synchronization on both Macs in your sync app, then select the site and use its named **Start** button on the next Mac. When the conditions are met, it backs up the local DB and starts from the latest shared generation. If the history has branched, selecting or starting the affected site opens its generation chooser when the history is ready for review. See [Back up and share across Macs](data-and-sync.md#back-up-and-share-across-macs).

To build from source, see [Build and package](development.md#build-and-package).
