# 静的サイト・PHP サイト

[English](../en/sites.md) · [README](../../README.ja.md)

## サイトの作成と起動

ダッシュボードで「サイトを追加…」を押し、「空の PHP サイト」または「静的サイト」を選んでサイト ID を入力します。PHP サイトでは「PHP 系列」を選び、必要に応じて「DB を作成する」を選択します。既定のサイトフォルダはデータ保存フォルダの `htdocs/<site-id>/` です。別のフォルダを使う場合は「既存フォルダ」で `htdocs/` 配下から選びます。「作成」を押し、サイト詳細の「起動」を押してから、表示された URL を開きます。

![DB を作成する空の PHP サイトの追加画面](../screenshots/add-php-site-ja.png)

*「空の PHP サイト」と「PHP 系列」を選び、必要に応じて「DB を作成する」を選択します。*

![URL と検出された PHP のバージョンを表示する稼働中の PHP サイト](../screenshots/php-site-running-ja.png)

*index ファイルを置いたサイトを起動した後、サイト詳細で「公開中」と URL を確認します。*

先に[同梱 CLI](setup.md#同梱-cli-と初回確認)を設定します。CLI の例で使う `php_series` には、用途に合った導入済みの系列を指定します。

```sh
"$localweb" site create --id demo --kind php --php "$php_series" --db
"$localweb" start demo
"$localweb" status --check-pages
"$localweb" logs "php-fpm-$php_series"
```

`--path` で相対パスを変更できます。既存フォルダを指定する場合は `--existing-folder` を併用します。サイトモードは localhost または 127.0.0.1 の個別 URL で配信し、ルートは HTTP 403 を返します。

## 既存ファイルの登録と PHP 切り替え

1. データ保存フォルダの `htdocs/` 内にサイトを配置します。1 サイトにつき 1 ディレクトリを使います。データ保存フォルダの `htdocs/` 直下の単独 PHP ファイルも登録できます。
2. サイトを登録し、Apache の上書き設定を確認します。

   ```sh
   "$localweb" site add --id demo --path demo --kind php --php "$php_series" --db
   "$localweb" site check-htaccess --id demo
   ```

   このガイドのサイトには `static` または `php` を指定します。PHP は `--php` で指定でき、省略時は 8.6、または利用可能な最新系列を選びます。`--db` はサイト専用 DB とアカウントを使います。`--db-name` と `--name` で DB 名と表示名を指定できます。独自 PHP アプリは `require getenv('LOCALWEB_SITE_CONFIG')` から `socket`、`database`、`user`、`password` を読み込めます。
3. 別の系列が必要なら、[対応する formula](setup.md#php-系列の選択と更新)を導入し、「PHP を再検出」で Homebrew の PHP 系列と PHP-FPM を調べ直します。サイト詳細の「PHP 系列」で切り替えます。選択済みの系列が見つからない場合は、その系列を再導入するか、新しい系列を明示的に選びます。

CLI で切り替える場合は、切り替え先の系列が導入済みであることを確認し、コマンドを実行する前にその系列を `php_series` に代入し直します。

```sh
"$localweb" site set-php --id demo --php "$php_series"
```

## サイト登録なしの htdocs 配信

ダッシュボードの「起動方法」で「Apache のみ」または「Apache＋PHP」を選び、「起動」を押します。データ保存フォルダの `htdocs/` にあるフォルダを `http://localhost:18080/<フォルダ名>/` で開けます。ポートを変更している場合は、画面に表示される URL を使います。

- **Apache のみ**は HTML・CSS・画像などを配信し、`index.html` を優先します。PHP 系ファイルへのアクセスは 403 になります。
- **Apache＋PHP**は選んだ PHP-FPM 系列で `.php` を実行し、`index.php`、`index.html` の順に探します。他の PHP 系拡張子は 403 になります。
- どちらも MariaDB は起動しません。ディレクトリ一覧は既定で無効です。
- 両モードの `.htaccess` で `DirectoryIndex`、`IndexIgnore`、`Require`、従来形式の `Order`／`Deny`／`Allow`、`RewriteEngine`／`RewriteRule`、`AddType`、`ForceType`、`AddHandler`、`SetHandler` を使えます。「Apache＋PHP」では、存在しないパスを `index.php` に内部書き換えして PHP-FPM で実行できます。
- `Options` で変更できるのは `Indexes` だけです。`FollowSymLinks`、`SymLinksIfOwnerMatch`、`ExecCGI`、`Includes` や、Basic 認証用のディレクティブは使えません。

アプリのファイル名による配信制限は `.htaccess` より優先されます。「Apache のみ」では、型やハンドラーを指定しても、書き換え先が PHP 系ファイルでも、ソースは配信されません。DB を使う登録済みサイトのフォルダは 403 になるため、「サイト」を選んで該当サイトを起動してください。同期で別の Mac のサイト登録が反映された場合は、htdocs モードを起動し直してください。

公開中のサイトがある場合、htdocs は起動できません。各サイトで「停止して保存」を実行するか、上部の「停止」を押し、改めて起動してください。CLI では `save <site>` を実行してから再試行します。

サイトが停止中なら、未保存の DB があっても htdocs を起動できます。起動時は稼働中の MariaDB を停止し、ローカルの DB、未保存状態、共有世代を保持します。上部の「停止」は htdocs の停止時にも、未保存変更、保存保留、前回の保存失敗がある停止済みサイトの DB を保存します。[DB 世代の保存と復元](data-and-sync.md#db-世代の保存と復元)を参照してください。CLI の `stop` はサービスの停止だけを行います。最後に起動したモードと PHP 系列は各 Mac のローカル状態に保存されます。

両モードで、SQL ダンプのアーカイブ、`.phtml` や `.phar` などの PHP 代替拡張子、`.inc`、ドットファイル、PHP のバックアップ、WordPress の設定は HTTP で取得できません。サイトモードの静的サイトでは `.php` も拒否します。PHP はディスクから include ファイルを読み込めます。サイトとヘルスチェックの待受は localhost と 127.0.0.1 を受け付け、絶対 URI 形式と CONNECT を拒否します。

```sh
"$localweb" htdocs start
"$localweb" htdocs start --php "$php_series"
"$localweb" status --json
"$localweb" stop
```

## .htaccess で一覧を設定する

対象フォルダの `.htaccess` に `Options +Indexes` を書くと、インデックスファイルが見つからない場合に、そのフォルダと配下で一覧が表示されます。配下のフォルダで一覧を止めるには、そのフォルダの `.htaccess` に `Options -Indexes` を書きます。`.htaccess` の変更は次のリクエストから反映されます。

```apache
Options +Indexes
IndexIgnore *.bak
DirectoryIndex disabled
DirectoryIndex welcome.html

<Files "private.txt">
    Require all denied
</Files>
```

`IndexIgnore` は一覧から名前を隠します。直接アクセスを拒否するには `Require all denied` を使います。`DirectoryIndex disabled` で既定の候補を消し、続く行で `welcome.html` を指定しています。一覧だけ表示する場合は `DirectoryIndex disabled` の行だけを使います。

## サイトを削除する

対象サイトを停止し、サイト詳細で「サイトを削除…」を押します。「削除するもの」と「残すもの」を確認し、「削除」を押します。サイト登録と、この Mac のサイト専用 DB・アカウント・接続設定・状態が削除されます。ほかのサイトと共用する DB とアカウントは残ります。ローカル DB が存在する場合、アプリは削除前のダンプをローカル root の `backups/` に保存します。保存済みの DB 世代は、データ保存フォルダの `deleted-site-generations/` に移します。

サイトフォルダは既定で残ります。アプリが新規作成したフォルダは「フォルダもゴミ箱へ移す」（CLI では `--delete-folder`）を選ぶとゴミ箱へ移せます。残したフォルダは、再登録時に既存フォルダとして指定できます。WordPress の新規インストールには空のフォルダを用意します。

確認後に登録内容やフォルダが変わった場合は、削除計画を開き直してください。保留中の DB ダンプの内容が記録と一致しない場合や、別のサイトも同じダンプを参照する場合は、削除を中止します。

削除処理中に、同じフォルダやその親・子を使う登録を検出すると、以降の削除を中断します。現存するフォルダ、登録、DB を保持し、完了済みの処理はそのままです。その他の理由で削除に失敗した場合は、登録一覧を書き戻す直前にもう一度読みます。書き戻し時に競合を検出した場合は削除前の登録行をこの Mac の `backups/deleted-registration-*/deleted-registration.json` に保存し、「復元未完了」と退避先を表示します。ゴミ箱から戻す際に同名登録やパスの競合があれば、元のフォルダを退避先に残し、その場所を表示します。同期フォルダを使う Mac 間では、最終照合から書き込みまでの同時更新を完全には防げません。

```sh
"$localweb" site delete --id demo --dry-run
"$localweb" site delete --id demo --yes --plan-token "<UUID>"
```

確認した計画のトークンを使います。計画や登録が変わった場合は確認し直します。

ダッシュボードに削除の中断が表示されたら、「削除を完了」で記録を確認します。登録の競合などで再開できないときも、「中断記録を破棄」で残っているファイルとデータをそのままにできます。完了済みの削除手順はそのままです。CLI では中断記録を確認し、新しく表示された計画トークンで破棄します。

```sh
"$localweb" site resume-delete --id demo --dry-run
"$localweb" site resume-delete --id demo --yes --plan-token "<UUID>" --discard-record
```
