# Static and PHP sites

[日本語](../ja/sites.md) · [README](../../README.md)

## Create and start a site

Click **Add Site…** in the dashboard. Select **Empty PHP Site** or **Static site**, then enter the site ID. For a PHP site, choose a **PHP Series** and select **Create a database** if needed. The default site folder is `htdocs/<site-id>/` in the data folder. To use another folder, select **Existing Folder** and choose a folder under `htdocs/`. Click **Create**. Click **Start** in the site details, then open the URL shown there.

Static sites use Apache alone. PHP sites registered without a database use Apache and the selected PHP-FPM series. Neither requires or starts MariaDB. Starting a site registered with a database, such as WordPress, also starts MariaDB. MariaDB keeps running while another site or DB Administration uses it.

![Add Site form for an empty PHP site with Create a database unchecked](../screenshots/add-php-site-en.png)

*Choose **Empty PHP Site**, a **PHP Series**, and **Create a database** if needed.*

![Running PHP site showing its URL and detected PHP version](../screenshots/php-site-running-en.png)

*After starting a site with an index file, check **Published** and the URL in the site details.*

Set up the [bundled CLI](setup.md#bundled-cli-and-first-checks) first. For the CLI examples, set `php_series` to an installed series that meets your site’s requirements.

```sh
"$localweb" site create --id demo --kind php --php "$php_series" --db
"$localweb" start demo
"$localweb" status --check-pages
"$localweb" logs "php-fpm-$php_series"
```

The dashboard reports service health while checking published pages one at a time. The CLI prints service health first with `status --check-pages`, then waits up to 15 seconds per page for the site results. Adding `--json` limits the additional wait to about 0.85 seconds for all pages combined. Sites with a queued or unanswered request have `pageCheckPending: true`.

`--path` sets a different relative path. Use it with `--existing-folder` to create a registration for an existing folder. Site mode serves individual site URLs under localhost or 127.0.0.1 and returns HTTP 403 at the root.

<a id="db-admin"></a>

## Database administration

DB Administration shows the status of MariaDB. Use **Start MariaDB**, **Stop MariaDB**, **Open phpMyAdmin**, and **Close phpMyAdmin** without selecting a site first. A disabled action’s tooltip and **Details…** explain why the action is unavailable. Details also shows phpMyAdmin status, active database users, the last check time, connection details, and PHP settings. **Check status** refreshes this information and removes administration grants for deleted sites.

Open phpMyAdmin starts MariaDB if needed and uses a localhost port in the range 40000–40799. Close phpMyAdmin leaves MariaDB running. If Stop MariaDB lists active users, close phpMyAdmin or stop the listed sites and retry.

For first-time setup, start MariaDB and open **Details… → DB Administration Settings…**, or open **Settings…** and scroll to **DB Administration**. Enter the new password twice and choose **Set password**. Use this section to change the password and select the PHP series for phpMyAdmin on this Mac.

Sign in as `_lws_db_admin` with the password you set. The account can administer the databases of registered sites. **Configured** means the account was verified on the running database. **Setup recorded (unverified)** means this Mac has a setup record and verification is pending.

Views, triggers, routines and events created in phpMyAdmin as `_lws_db_admin`, including imported SQL without an explicit definer, inherit the administration account as definer. If the regular site database user could not restore them, saving stops and identifies the object types and names. The previous generation and the unsaved marker remain. Change each definer to the site database user in phpMyAdmin, then save again.

Changes made through DB Administration to a stopped site count as unsaved. The next start retains those changes even when a newer shared generation exists.

To check status from the CLI, run `"$localweb" db-admin db-status --observe --json`. A busy result means another operation is in progress.

```sh
"$localweb" db-admin db-status
"$localweb" db-admin db-start
"$localweb" db-admin status
"$localweb" db-admin set-password
"$localweb" db-admin info
"$localweb" db-admin php --series 8.3
"$localweb" db-admin open
"$localweb" db-admin stop
"$localweb" db-admin db-stop
```

Open **Details…** and use **PHP for DB administration** to see the PHP-FPM series, exact version, and compatibility and choose a series for this Mac. Set serving PHP in each site’s settings. **Verified** means the login page responded. **Untested** means the series meets the requirements and has yet to be tested at startup. **Startup error** means the last attempt recorded an error. **Does not meet requirements** indicates a version or extension mismatch. **Requirements unavailable** means the app could not read the distribution’s requirements. Follow the guidance in the panel when phpMyAdmin is unavailable.

Install phpMyAdmin with `brew install phpmyadmin`.

phpMyAdmin 5.2.3 officially requires PHP 7.2.5 or later. Its release notes list fixes for some PHP 8.4 and 8.5 deprecation warnings. [Official requirements](https://docs.phpmyadmin.net/en/release_5_2_3/require.html) · [Release notes](https://www.phpmyadmin.net/news/2025/10/8/phpmyadmin-523-is-released/)

In DB Administration, click Details… to see the phpMyAdmin version and the verification status of PHP on this Mac. After installing PHP, click Redetect PHP.

![DB Administration showing MariaDB status, phpMyAdmin controls, and the account name](../screenshots/db-admin-en.png)

*This example shows MariaDB stopped. Starting a WordPress site normally starts MariaDB too.*

When you quit from the app menu or press ⌘Q, the app shows **Preparing to quit…** at the top, or **Preparing to save databases…** if there are databases to save. When saving begins, it changes to **Saving databases…**, with the site name when available. If no database needs saving, the app proceeds to stop services.

## Register files and switch PHP

1. Place each site in a separate directory beneath `htdocs/` in the data folder. You can also register a single PHP file directly in `htdocs/`.
2. Register the site and check its Apache overrides.

   ```sh
   "$localweb" site add --id demo --path demo --kind php --php "$php_series" --db
   "$localweb" site check-htaccess --id demo
   ```

   Use `static` or `php` for the sites in this guide. Select PHP with `--php`. The default is 8.6 if available, otherwise the newest available series. `--db` uses a dedicated database and account. `--db-name` and `--name` set the database name and display name. Custom PHP applications can read `socket`, `database`, `user`, and `password` from the array returned by `require getenv('LOCALWEB_SITE_CONFIG')`.
3. To switch series, install the [corresponding formula](setup.md#choose-and-update-php-series). Click **Redetect PHP** to rescan PHP and PHP-FPM, then use **PHP Series** in the site details to switch series. If the selected series is missing, reinstall it or explicitly select another series.

For the CLI, confirm that the target series is installed and update `php_series` to that series before running the command.

```sh
"$localweb" site set-php --id demo --php "$php_series"
```

## Serve htdocs without registering sites

Choose **Apache Only** or **Apache + PHP** under **Startup Mode**. **Document Root** shows the path to the `htdocs/` directory Apache serves. **Open Folder** shows it in Finder even while Apache is stopped.

Click **Start** and watch each service start on the dashboard. Once Apache serves `htdocs/`, click **Open in Browser** to visit the **Access URL**. To visit a subfolder, append its name and a trailing `/`. The browser button stays disabled while Apache serves only registered sites.

- **Apache Only** serves HTML, CSS, images, and other static files and prefers `index.html`. PHP files return HTTP 403.
- **Apache + PHP** executes `.php` with the selected PHP-FPM series and checks for `index.php` before `index.html`. Other PHP extensions return 403.
- Neither mode starts MariaDB. Both disable directory indexes by default.
- Both modes recognize `DirectoryIndex`, `IndexIgnore`, `Require`, legacy `Order`/`Deny`/`Allow`, `RewriteEngine`/`RewriteRule`, `AddType`, `ForceType`, `AddHandler`, and `SetHandler` in `.htaccess`. In **Apache + PHP**, rewrites can route nonexistent paths internally to `index.php` for PHP-FPM.
- `Options` accepts only `Indexes`. `FollowSymLinks`, `SymLinksIfOwnerMatch`, `ExecCGI`, `Includes`, and Basic authentication directives are unavailable.

The file protection rules take precedence over `.htaccess`. **Apache Only** blocks access to PHP source even when a handler or media type is set, including a rewrite to a PHP file. Registered database-backed site folders return 403 in htdocs mode. Start the corresponding site in site mode. If sync delivers new site registrations from another Mac, restart htdocs mode.

Before starting htdocs, stop running sites individually in the site details or together under **Start and Stop**. The button reads **Stop and Save Database** when there is a database to save and **Stop** otherwise. With the CLI, run `save <site>` and retry. Starting htdocs stops MariaDB unless DB Administration is using it. Local data, unsaved changes, and shared generations are preserved. Even in htdocs mode, the dashboard shows **Stop and Save Database** if a stopped site has unsaved changes, a pending save, or a previous save failure. Clicking it saves those databases too. See [saving and restoring database generations](data-and-sync.md#save-and-restore-database-generations). CLI `stop` only stops services. The last mode and PHP series are saved locally on each Mac.

Both modes block SQL dump archives, PHP alternatives such as `.phtml` and `.phar`, `.inc`, dotfiles, PHP backups, and WordPress configuration over HTTP. Static sites in site mode also block `.php`. PHP can still read private includes from disk. Site and health listeners accept localhost and 127.0.0.1 and reject absolute-form request targets and CONNECT.

```sh
"$localweb" htdocs start
"$localweb" htdocs start --php "$php_series"
"$localweb" status --json
"$localweb" stop
```

## Configure directory indexes with .htaccess

Use `Options +Indexes` in a folder's `.htaccess` to list files when there is no index file. Use `Options -Indexes` to turn listings off in a subdirectory. Changes apply on the next request.

```apache
Options +Indexes
IndexIgnore *.bak
DirectoryIndex disabled
DirectoryIndex welcome.html

<Files "private.txt">
    Require all denied
</Files>
```

`IndexIgnore` hides names from listings. `Require all denied` blocks direct access. `DirectoryIndex disabled` clears the default candidates. The next line sets `welcome.html` as the index. For listing only, keep `DirectoryIndex disabled` and omit the `welcome.html` line.

## Delete a site

Stop the site and click **Delete Site…** in the site details. Review **Items to Delete** and **Items to Keep**, then click **Delete**. The app removes the registration and the dedicated database, account, connection settings, and state on this Mac. It retains databases and accounts shared with other sites. Before deleting an existing local database, the app saves a dump to `backups/` in the local root. Saved generations move to `deleted-site-generations/` in the data folder.

The site folder stays by default. For WordPress, select **Also move the WordPress folder to the Trash** to see the absolute path. This option can include an existing folder when it is inside `htdocs`, has no symbolic links in its path, does not overlap another site, and contains a regular `wp-config.php` or `wp-load.php` directly inside it. An app-created folder whose identity still matches can also be moved. If the option is unavailable, the plan explains why. An invalid path or a conflicting registration prevents the deletion plan from opening.

For other sites, **Move the folder to Trash as well** is available for eligible app-created folders. The CLI uses the same checks with `--delete-folder`. To reuse a retained folder, select it when registering the site again. A new WordPress installation requires an empty folder.

Reopen the deletion plan if the registration or folder has changed. The app stops if the pending dump differs from its record or another site references it. If another registration using the same folder, a parent, or a child appears during deletion, further deletion stops. The app keeps the remaining folder, registration, and database and retains completed changes. For other failures during the initial deletion attempt, the app rereads the registry before restoring it. If there is a conflict, it saves the original registration to `backups/deleted-registration-*/deleted-registration.json` and reports **Restore incomplete** with the backup path. If a name or path conflict blocks a move back from the Trash, the folder stays at the archive location and the app shows that path. Shared storage can still deliver concurrent changes between the final check and write.

```sh
"$localweb" site delete --id demo --dry-run
"$localweb" site delete --id demo --yes --plan-token "<UUID>"
```

Use the token issued for the reviewed plan. Review again if the plan or registration changes.

When the dashboard shows an interrupted deletion, click **Finish Deletion** to review it. Choose **Discard Interruption Record** to leave the remaining files and data in place, including when a conflicting registration blocks resuming. Completed deletion steps stay in effect. In the CLI, review the record and use the new plan token to discard it.

```sh
"$localweb" site resume-delete --id demo --dry-run
"$localweb" site resume-delete --id demo --yes --plan-token "<UUID>" --discard-record
```
