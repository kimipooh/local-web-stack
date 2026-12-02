# Static and PHP sites

[日本語](../ja/sites.md) · [README](../../README.md)

## Create and start a site

Click **Add Site…** in the dashboard. Select **Empty PHP Site** or **Static site**, then enter the site ID. For a PHP site, choose a **PHP Series** and select **Create a database** if needed. The default site folder is `htdocs/<site-id>/` in the data folder. To use another folder, select **Existing Folder** and choose a folder under `htdocs/`. Click **Create**. Click **Start** in the site details, then open the URL shown there.

![Add Site form configured for an empty PHP site with a database](../screenshots/add-php-site-en.png)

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

`--path` sets a different relative path. Use it with `--existing-folder` to create a registration for an existing folder. Site mode serves individual site URLs under localhost or 127.0.0.1 and returns HTTP 403 at the root.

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

In the dashboard, choose **Apache Only** or **Apache + PHP** under **Startup Mode**, then click **Start**. Open folders under the data folder's `htdocs/` at `http://localhost:18080/<folder>/` or use the URL shown for your configured port.

- **Apache Only** serves HTML, CSS, images, and other static files and prefers `index.html`. PHP files return HTTP 403.
- **Apache + PHP** executes `.php` with the selected PHP-FPM series and checks for `index.php` before `index.html`. Other PHP extensions return 403.
- Both modes leave MariaDB stopped and disable directory indexes by default.
- Both modes recognize `DirectoryIndex`, `IndexIgnore`, `Require`, legacy `Order`/`Deny`/`Allow`, `RewriteEngine`/`RewriteRule`, `AddType`, `ForceType`, `AddHandler`, and `SetHandler` in `.htaccess`. In **Apache + PHP**, rewrites can route nonexistent paths internally to `index.php` for PHP-FPM.
- `Options` accepts only `Indexes`. `FollowSymLinks`, `SymLinksIfOwnerMatch`, `ExecCGI`, `Includes`, and Basic authentication directives are unavailable.

The file protection rules take precedence over `.htaccess`. **Apache Only** blocks access to PHP source even when a handler or media type is set, including a rewrite to a PHP file. Registered database-backed site folders return 403 in htdocs mode. Start the corresponding site in site mode. If sync delivers new site registrations from another Mac, restart htdocs mode.

If sites are running, use **Stop and Save** for each or use the dashboard’s top **Stop** before starting htdocs mode. With the CLI, run `save <site>` and retry. Starting htdocs stops a running MariaDB and preserves local data, unsaved state, and shared generations. The dashboard’s **Stop** also saves stopped sites with unsaved changes, a pending save, or a previous save failure when stopping htdocs. See [saving and restoring database generations](data-and-sync.md#save-and-restore-database-generations). CLI `stop` only stops services. The last mode and PHP series are saved locally on each Mac.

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

The site folder stays by default. If the app created it, you can move it to the Trash by selecting **Move the folder to Trash as well** or using `--delete-folder` in the CLI. To reuse a retained folder, select it when registering the site again. A new WordPress installation requires an empty folder.

Reopen the deletion plan if the registration or folder has changed. The app stops if the pending dump differs from its record or another site references it. If another registration using the same folder, a parent, or a child appears during deletion, further deletion stops. The app keeps the remaining folder, registration, and database and retains completed changes. For other failures it rereads the registry before restoring it. If there is a conflict, it saves the original registration to `backups/deleted-registration-*/deleted-registration.json` and reports **Restore incomplete** with the backup path. If a name or path conflict blocks a move back from the Trash, the folder stays at the archive location and the app shows that path. Shared storage can still deliver concurrent changes between the final check and write.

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
