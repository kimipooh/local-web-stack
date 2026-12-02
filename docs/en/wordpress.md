# WordPress

[日本語](../ja/wordpress.md) · [README](../../README.md)

## Create WordPress

Install WP-CLI as shown in [setup](setup.md). If you’re serving htdocs, stop it before creating WordPress.

Click **Add Site…** in the dashboard and choose **WordPress**. Enter a site ID. Under **PHP Series**, choose a series compatible with WordPress and the themes and plugins you plan to use. Enter **Admin Username**, **Admin Email**, and **Admin Password**. Under the data folder’s `htdocs/`, use **Create New** for a new folder or **Existing Folder** to select an empty folder.

![Add Site form with WordPress and administrator fields](../screenshots/add-site-en.png)

*Choose **WordPress** and a **PHP Series**, then enter the administrator details.*

The app downloads WordPress during creation. Before clicking **Create**, [check the selected PHP CLI’s main php.ini and set the extraction memory limit](setup.md#wordpress-extraction-memory). Click **Create**, then click **Start** in the site details. Sign in at `/wp-admin/` on the site URL.

Set up the [bundled CLI](setup.md#bundled-cli-and-first-checks) first. Set `php_series` to the installed series you selected and `admin_email` to the administrator’s email address.

```sh
"$localweb" site create --id blog --kind wordpress --php "$php_series" --admin-user admin \
  --admin-email "$admin_email" --admin-password-stdin < /path/to/password-file
```

Supply the password through stdin from a file readable only by you. CLI creation defaults to Japanese. Use `--locale` for another locale.

## Retry after a failed creation

WP-CLI can exhaust PHP CLI’s 128M `memory_limit` while extracting WordPress. On 2026-11-28, a standalone `core download` test for the Japanese locale with WP-CLI 2.12.0 reproduced the error on PHP 8.3.37 and 8.5.13. On PHP 8.6.0, the test covered only download and extraction at 128M, and both passed. PHP serving, WordPress site creation, and login were untested on 8.6.0. Before retrying, follow the [main php.ini procedure](setup.md#wordpress-extraction-memory) to check the file and limit and set at least 256M. The app’s WP-CLI skips both `conf.d` and shared `config/php.ini`. Changing the main file also affects other PHP CLI and PHP-FPM processes using that series on this Mac. Local Web Stack’s PHP-FPM loads shared `config/php.ini` later.

In an isolated run using PHP 8.5.13 with only WP-CLI raised to 256M, Local Web Stack 0.9.2 created WordPress 7.1.5 (ja) and administrator login passed. A separate WP-CLI download test with `-d memory_limit=256M` confirmed the effect on extraction. The app test used an unchanged main `php.ini`.

The download runs before the app creates the DB, and registration is the last step. If creation fails after DB setup begins, the app attempts to remove the DB, account, connection settings, and local state it created. It tries to archive an app-created folder in the local root under `backups/failed-*`, or uses the Trash when moving across volumes. It leaves an existing folder and any extracted files in place. Check the error, any reported cleanup failures and archive location, the destination folder, and the site list. Retry with a new or empty folder once the intended ID and DB name are free. If either is still in use, resolve the reported conflict or use a fresh ID and folder. Keep any data you still need.

## Register an existing WordPress site

Place the existing site under `htdocs/` in the data folder. Register it with a PHP series the site supports. Registering files does not import the database. For a site from MAMP, follow the [migration guide](mamp-migration.md). For a site with a saved Local Web Stack generation, see [save and restore](data-and-sync.md). Before starting manually registered files, make sure the config points to the intended local database.

```sh
"$localweb" site add --id my-blog --path my-blog --kind wordpress --php 8.3 --db-name my_blog
```

## Check and update WordPress

On the original Mac, click the dashboard’s top **Stop** or quit normally and check the save result. A DB that matches a saved generation does not create a new generation. If the save result says the site was not saved to shared storage, check the local backup path. Confirm synchronization on both Macs in your sync app, then use the usual **Start** on the next Mac. When the conditions are met, it backs up the local DB and starts from the latest shared generation. If the history has branched, selecting or starting the affected site opens its generation chooser when the history is ready for review. See [Back up and share across Macs](data-and-sync.md#back-up-and-share-across-macs).

After importing from MAMP or registering an existing WordPress site, start the site and check the versions of WordPress core, plugins, and themes and update them. Sign in at `/wp-admin/` as an administrator and open **Dashboard → Updates**. Check individual versions under **Plugins** and **Appearance → Themes**. For multisite, open **Updates** in **Network Admin**.

To use WP-CLI, start the site and run Homebrew’s `wp` with the selected PHP series. This example uses standard `php`. Set `php_formula`, `site_dir`, and `site_config` to the actual formula, WordPress folder, and connection file. The connection file is `config/db-<site-id>.php` under the Mac’s local root.

```sh
(
  brew_prefix="$(brew --prefix)"
  php_formula="php"
  site_dir="/path/to/data/htdocs/my-blog"
  site_config="/path/to/local-environment/config/db-my-blog.php"
  wp() {
    LOCALWEB_SITE_CONFIG="$site_config" \
      "$brew_prefix/opt/$php_formula/bin/php" "$brew_prefix/bin/wp" \
      --path="$site_dir" --skip-packages "$@"
  }
  wp core version
  wp plugin list
  wp theme list
  wp core update
  wp plugin update --all
  wp theme update --all
)
```

## Delete WordPress

Follow the [site deletion procedure](sites.md#delete-a-site). The folder is normally retained. Creating WordPress again requires an empty folder.
