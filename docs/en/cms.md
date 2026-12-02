# Install a CMS manually

[日本語](../ja/cms.md) · [README](../../README.md)

## Prepare the site and open the installer

Check the CMS requirements for PHP, extensions, and the database. For a database managed by Local Web Stack, check that the CMS can connect through a Unix socket. See [how to install and choose PHP](setup.md#choose-and-update-php-series).

1. Click **Add Site…** in the dashboard and choose **Empty PHP Site**. Fill in **Site ID** with the ID you’ll use for `htdocs/<site-id>/` in step 2. Under **PHP Series**, select a series compatible with the CMS. Enable **Create a database** if the CMS needs one, then click **Create**.
2. Put the CMS files in `htdocs/<site-id>/` in the data folder. If you specified a relative path, use that folder under `htdocs/`.
3. In the site details, click **Start**, then **Open Site** to open the CMS installer.
4. If you created a database, open **Connection Details** in the site details. In the CMS installer, enter the database name, user, and password. If the CMS supports the `localhost:<socket>` format, use it for the host. Otherwise, follow the CMS instructions to pass the socket path shown in **Connection Details**. If the installer has separate host and socket fields, enter `localhost` in the host field and the path in the socket field. Save the settings in the CMS.
5. For a site with a database, click **Stop and Save** when done. If the DB matches a verifiable saved generation, the app skips creating a new one.

For the site creation and startup screens, see [Create and start a site](sites.md#create-and-start-a-site).

## Database connections across Macs

The socket is in each Mac’s local root. A hard-coded socket path can fail on another Mac with a different username or local root. When sharing the site, load the per-Mac PHP connection file from `LOCALWEB_SITE_CONFIG`, as WordPress does. Use the keys your CMS expects. Custom PHP apps can load the connection details the same way.

```php
$configPath = getenv('LOCALWEB_SITE_CONFIG');
if (!$configPath || !is_readable($configPath)) {
    throw new RuntimeException('Could not read the database connection settings');
}
$db = require $configPath;
$connection = [
    'database' => $db['database'],
    'user' => $db['user'],
    'password' => $db['password'],
    'host' => 'localhost:' . $db['socket'],
];
```

For PDO MySQL, use `mysql:unix_socket=<socket>;dbname=<database>`. Check that the CMS supports Unix sockets before installing it. Local Web Stack’s MariaDB requires a socket connection.

## Verified example

In a local test on 2026-11-27 with Local Web Stack 0.7.0 (build 4.7.0), Joomla 6.2.1, and PHP 8.3, the browser-based installation check stopped at the installer screen. The app displayed the database connection details. Installation used Joomla’s CLI with mysqli and a Unix socket. The public page returned HTTP 200 and administrator login succeeded.

## If you use WordPress

See [Create and delete WordPress sites](wordpress.md) for built-in creation, registration, updates, and deletion.
