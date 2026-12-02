# CMS の手動導入

[English](../en/cms.md) · [README](../../README.ja.md)

## サイトを用意して導入画面を開く

CMS が必要とする PHP 系列・拡張・データベースを確認します。Local Web Stack が管理する DB を使う場合は、CMS が Unix ソケットで接続できることを確認してください。[PHP の導入と系列の選択](setup.md#php-系列の選択と更新)

1. ダッシュボードで「サイトを追加…」を押し、「空の PHP サイト」を選びます。「サイト ID」に、手順 2 の `htdocs/<サイトID>/` で使う ID を入力します。「PHP 系列」で CMS に対応する系列を選びます。CMS が DB を必要とする場合は「DB を作成する」を選んでから「作成」を押します。
2. データ保存フォルダの `htdocs/<サイトID>/`（相対パスを指定した場合は `htdocs/` 配下の指定先）に CMS のファイルを配置します。
3. サイト詳細で「起動」、続けて「サイトを開く」を押し、CMS の導入画面を開きます。
4. DB を作成した場合は、サイト詳細の「接続情報」を開きます。CMS の導入画面に DB 名、ユーザー、パスワードを入力します。CMS が `localhost:<ソケット>` の書式に対応していれば、その書式でホストを入力します。対応していない場合は、CMS の指定方法に従って「接続情報」に表示されたソケットのパスを渡します。ホストとソケットが別欄なら、ホストに `localhost`、ソケット欄にパスを入力します。入力した内容を CMS 側で保存します。
5. DB を使うサイトでは、作業を終えたら「停止して保存」を押します。確認できる保存済み世代と DB の内容が一致する場合は、新しい世代を作りません。

サイトの作成と起動の画面は[サイトの作成と起動](sites.md#サイトの作成と起動)を参照してください。

## 複数の Mac での DB 接続

ソケットは各 Mac のローカル root 内にあります。CMS の設定にパスを直接書くと、ユーザー名やローカル root が異なる Mac で接続できません。複数の Mac で使う場合は、CMS の設定ファイルを編集します。WordPress と同様に、固定値の代わりに `LOCALWEB_SITE_CONFIG` が指す PHP ファイルから接続情報を読み込みます。以下の配列のキーは CMS が使う名前に合わせてください。独自 PHP アプリもこの方法で接続情報を読み込めます。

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

PDO MySQL で接続する場合は、DSN に `mysql:unix_socket=<ソケット>;dbname=<DB名>` を使えます。ソケット指定に対応しない CMS は、このアプリが管理する MariaDB へ接続できないため、導入前に CMS の対応を確認してください。

## 確認した例

2026-11-27 に Local Web Stack 0.7.0（ビルド 4.7.0）、Joomla 6.2.1、PHP 8.3 で行ったローカル試験では、ブラウザでは導入画面の表示までを確認し、アプリで DB の接続情報を確認できました。インストールは Joomla の CLI で mysqli と Unix ソケットを使って行いました。公開画面は HTTP 200 を返し、管理画面にログインできました。

## WordPress を使う場合

アプリでの作成・登録・更新・削除は[WordPress の作成・削除](wordpress.md)を参照してください。
