# 静的サイト・PHP サイト

[English](../en/sites.md) · [README](../../README.ja.md)

## サイトの作成と起動

ダッシュボードで「サイトを追加…」を押し、「空の PHP サイト」または「静的サイト」を選んでサイト ID を入力します。PHP サイトでは「PHP 系列」を選び、必要に応じて「DB を作成する」を選択します。既定のサイトフォルダはデータ保存フォルダの `htdocs/<site-id>/` です。別のフォルダを使う場合は「既存フォルダ」で `htdocs/` 配下から選びます。「作成」を押し、サイト詳細の「起動」を押してから、表示された URL を開きます。

静的サイトは Apache だけで動きます。DB なしで登録した PHP サイトは Apache と登録した系列の PHP-FPM を使います。どちらも MariaDB は不要で、起動しません。WordPress など、DB を登録したサイトを起動すると MariaDB も起動します。ほかのサイトや DB 管理が使用中の MariaDB はそのまま動き続けます。

![「DB を作成する」がオフの空の PHP サイトの追加画面](../screenshots/add-php-site-ja.png)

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

ダッシュボードはサービスの状態を先に表示し、公開サイトのページを順に確認します。CLI の `status --check-pages` はサービス欄を先に出力し、各ページの結果を最大 15 秒ずつ待ちます。`--json` を併用すると、ページ確認の待ち時間は全サイト合わせて最大約 0.85 秒です。応答待ちや順番待ちのサイトには `pageCheckPending: true` が付きます。

`--path` で相対パスを変更できます。既存フォルダを指定する場合は `--existing-folder` を併用します。サイトモードは localhost または 127.0.0.1 の個別 URL で配信し、ルートは HTTP 403 を返します。

<a id="db-admin"></a>

## DB 管理

「DB 管理」に MariaDB の状態が表示されます。サイト一覧での選択に関係なく「MariaDB を起動」「MariaDB を停止」「phpMyAdmin を開く」「phpMyAdmin を終了」を使えます。操作できない理由はボタンのツールチップと「詳細…」で確認できます。「詳細…」には phpMyAdmin の状態、DB の使用元、確認時刻、接続情報、管理用 PHP も表示されます。「状態を確認」で状態を更新し、削除済みサイトの管理権限を整理します。

「phpMyAdmin を開く」は必要に応じて MariaDB を起動し、40000〜40799 の範囲から localhost のポートを使います。「phpMyAdmin を終了」しても MariaDB は稼働を続けます。「MariaDB を停止」で使用元が示された場合は、該当するサイトまたは phpMyAdmin を停止してから再試行してください。

初回は MariaDB を起動し、「詳細…」→「DB 管理の設定…」、または「設定…」の「DB 管理」を開きます。新しいパスワードを 2 回入力して設定します。ここでパスワードの変更と、この Mac の phpMyAdmin 用 PHP 系列の選択も行えます。

`_lws_db_admin` と設定したパスワードでログインします。このアカウントは登録済みサイトの DB を管理できます。「設定済み」は稼働中の DB で確認できた状態です。「設定記録あり（未確認）」はこの Mac に設定記録があり、アカウントは確認できていない状態です。

通常サイトのビュー・トリガー・ルーチン・イベントを phpMyAdmin の管理アカウント `_lws_db_admin` で作成すると、定義者を指定しない SQL の取り込みも含め、管理アカウントが定義者になります。サイトの DB 利用者の権限で復元できない場合、保存は対象の種類と名前を示して中止され、前の世代と未保存の印が残ります。phpMyAdmin で定義者をそのサイトの DB 利用者に変更し、もう一度保存してください。

DB 管理で停止中のサイトの DB を変更すると、次の起動でも未保存の変更として扱われます。共有側に新しい世代があっても自動では入れ替わりません。

CLI で状態を確認するには `"$localweb" db-admin db-status --observe --json` を実行します。`busy` は別の操作が進行中であることを示します。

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

「詳細…」の「DB 管理用 PHP」で PHP-FPM の系列・実際の版と互換状態を確認し、この Mac で使う系列を選びます。サイト配信用の PHP はサイトごとに設定します。「動作確認済み」はアプリでログイン画面が応答した組み合わせ、「未検証」は要件を満たし起動を検証していない組み合わせです。「起動時にエラー」は直近の起動でエラーを記録した状態です。「要件を満たさない」は版または拡張が要件外、「要件を取得できない」は配布物の要件を読み取れない状態です。開けないときは欄に表示された理由と次の操作を確認します。

phpMyAdmin は `brew install phpmyadmin` で導入できます。

phpMyAdmin 5.2.3 の公式要件は PHP 7.2.5 以上です。5.2.3 のリリースノートには PHP 8.4／8.5 の一部の非推奨警告への対応が記載されています。 [公式要件](https://docs.phpmyadmin.net/en/release_5_2_3/require.html) · [リリースノート](https://www.phpmyadmin.net/news/2025/10/8/phpmyadmin-523-is-released/)

「DB 管理」の「詳細…」で、この Mac の phpMyAdmin のバージョンと管理用 PHP の確認状況を確認できます。PHP を新しくインストールしたら「PHP を再検出」を押してください。

![MariaDB の状態、phpMyAdmin の操作、管理ユーザー名を表示する DB 管理欄](../screenshots/db-admin-ja.png)

*この画面例では MariaDB が停止中ですが、通常は WordPress サイトを起動すると MariaDB も起動します。*

⌘Q またはアプリメニューから終了すると、画面上部に「終了を準備中…」と表示されます。保存対象がある場合は「DB の保存を準備中…」と表示されます。保存が始まると「DB を保存中…」に変わり、分かる場合は対象サイト名も表示します。保存対象がなければサービス停止へ進みます。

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

「起動方法」で「Apache のみ」または「Apache＋PHP」を選びます。「ドキュメントルート」には Apache が配信する `htdocs/` のパスが表示されます。停止中でも「フォルダを開く」で Finder に表示できます。

「起動」を押すと、サービスごとに起動状況が変わります。Apache が `htdocs/` を配信し始めたら、「ブラウザで開く」で「アクセスURL」を開けます。サブフォルダを見るには URL の末尾にフォルダ名と `/` を加えます。サイトだけを公開している間はルートを開けません。

- **Apache のみ**は HTML・CSS・画像などを配信し、`index.html` を優先します。PHP 系ファイルへのアクセスは 403 になります。
- **Apache＋PHP**は選んだ PHP-FPM 系列で `.php` を実行し、`index.php`、`index.html` の順に探します。他の PHP 系拡張子は 403 になります。
- どちらも MariaDB は起動しません。ディレクトリ一覧は既定で無効です。
- 両モードの `.htaccess` で `DirectoryIndex`、`IndexIgnore`、`Require`、従来形式の `Order`／`Deny`／`Allow`、`RewriteEngine`／`RewriteRule`、`AddType`、`ForceType`、`AddHandler`、`SetHandler` を使えます。「Apache＋PHP」では、存在しないパスを `index.php` に内部書き換えして PHP-FPM で実行できます。
- `Options` で変更できるのは `Indexes` だけです。`FollowSymLinks`、`SymLinksIfOwnerMatch`、`ExecCGI`、`Includes` や、Basic 認証用のディレクティブは使えません。

アプリのファイル名による配信制限は `.htaccess` より優先されます。「Apache のみ」では、型やハンドラーを指定しても、書き換え先が PHP 系ファイルでも、ソースは配信されません。DB を使う登録済みサイトのフォルダは 403 になるため、「サイト」を選んで該当サイトを起動してください。同期で別の Mac のサイト登録が反映された場合は、htdocs モードを起動し直してください。

公開中のサイトがある場合、htdocs は起動できません。サイト詳細で個別に、または「起動と停止」でまとめて停止してから、改めて起動してください。どちらも保存する DB があれば「停止してDBを保存」、なければ「停止」と表示されます。CLI では `save <site>` を実行してから再試行します。

サイトが停止中なら、未保存の DB があっても htdocs を起動できます。起動時に MariaDB を停止しますが、DB 管理で使用中なら稼働を続けます。ローカルの DB、未保存状態、共有世代はそのまま残ります。htdocs の配信中も、停止済みサイトに未保存の変更、保存保留、前回の保存失敗があれば「停止してDBを保存」と表示され、その DB が保存対象になります。[DB 世代の保存と復元](data-and-sync.md#db-世代の保存と復元)を参照してください。CLI の `stop` はサービスの停止だけを行います。最後に起動したモードと PHP 系列は各 Mac のローカル状態に保存されます。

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

サイトフォルダは既定で残ります。WordPress では「WordPress のフォルダもゴミ箱に移す」をオンにすると、対象の絶対パスが表示されます。既存フォルダも、`htdocs` の内側にあり、経路にシンボリックリンクがなく、他サイトと重ならず、直下に通常ファイルの `wp-config.php` または `wp-load.php` があれば移せます。アプリが作成し、同じフォルダと確認できる場合も移せます。選べない場合は、削除計画に理由が表示されます。登録のパスが不正な場合や他の登録と競合する場合は、削除計画を開く時点で止まります。

ほかのサイトでは、条件を満たすアプリ作成フォルダを「フォルダもゴミ箱へ移す」で移せます。CLI で `--delete-folder` を使う場合にも同じ判定が適用されます。残したフォルダは再登録時に指定できます。WordPress の新規インストールには空のフォルダを用意します。

確認後に登録内容やフォルダが変わった場合は、削除計画を開き直してください。保留中の DB ダンプの内容が記録と一致しない場合や、別のサイトも同じダンプを参照する場合は、削除を中止します。

削除処理中に、同じフォルダやその親・子を使う登録を検出すると、以降の削除を中断します。現存するフォルダ、登録、DB を保持し、完了済みの処理はそのままです。初回の削除でその他の理由により失敗した場合は、登録一覧を書き戻す直前にもう一度読みます。書き戻し時に競合を検出した場合は削除前の登録行をこの Mac の `backups/deleted-registration-*/deleted-registration.json` に保存し、「復元未完了」と退避先を表示します。ゴミ箱から戻す際に同名登録やパスの競合があれば、元のフォルダを退避先に残し、その場所を表示します。同期フォルダを使う Mac 間では、最終照合から書き込みまでの同時更新を完全には防げません。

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
