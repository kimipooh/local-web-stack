# MAMP からの移行

[English](../en/mamp-migration.md) · [README](../../README.ja.md)

## 対象と準備

自動取り込みは単一サイトの WordPress が対象です。MAMP からの取り込みには、MAMP に同梱されている MySQL を使用します。macOS 版 MAMP 7.6 での取り込み試行実績があります。取り込みの可否は MySQL の構成やサイトによって異なります。既存のマルチサイトネットワークは、このガイドの「既存マルチサイトの移行」を参照してください。

- Local Web Stack の[初回設定](setup.md)を済ませ、対象サイトが動く PHP 系列と WP-CLI（`brew install wp-cli`）を用意します。
- MAMP で MySQL を停止し、取り込みが完了するまで停止したままにします。
- サイトフォルダの直下に `wp-config.php` が必要です。取り込み先では、未登録のサイト ID と、まだ存在しないか空のフォルダを指定します。DB 名は移行元と同じ名前を使うため、取り込み先で同名の DB やアカウントが使われている場合は取り込めません。
- MAMP のドキュメントルート直下の WordPress と、入れ子の WordPress を含むフォルダは対象外です。
- 取り込み中は同じローカル root の Apache や MariaDB が一時停止することがあります。サイトフォルダにシンボリックリンクがある場合は、コピー先でもサイト内で解決できる相対リンクを使用してください。

WordPress の設定や独自コードで DB 接続を切り替えるサイトでは、分離コピーを使って意図した DB に接続することを確認してから、自動取り込みに進みます。

Unix ソケットパスは終端を除いて 103 バイトまでです。正規化後のローカル root を、通常の MariaDB は 86 バイト以内、PHP-FPM 8.3 は 82 バイト以内、MAMP の試験復元は 57 バイト以内にします。既定の `~/Documents/LocalWeb` はユーザー名が 31 バイト以下なら試験復元の制限内です。長さで失敗した場合、`dumps-staging/check-*` と `migration/mamp-*` に作業記録などが残ります。短い同期対象外のローカル root で再試行してください。

MySQL 8.0 の延長サポートは 2026 年 4 月に終了しました。[Oracle のサポートポリシー](https://www.oracle.com/us/support/library/lifetime-support-technology-069183.pdf)

## アプリで取り込む

1. ダッシュボードの「MAMP 取込…」を開きます。MySQL が稼働中の場合は、MAMP で停止してから「再確認」を押します。
2. 一覧から、フォルダ・DB 名・マルチサイトの有無を確認して選びます。検出されない場所のサイトは「別のフォルダを選択…」で指定します。
3. 「サイト ID」を入力し、必要に応じて「表示名（省略可）」を入力します。「PHP 系列」を選び、「取り込む」を押します。表示名とフォルダ名の既定値はサイト ID です。
4. 完了画面で「サイトを開く」を押し、取り込んだサイトを確認します。次にサイト詳細で「停止してDBを保存」を押し、DB の初回世代をデータ保存フォルダに発行します。

![サイト未選択の MAMP 取り込み初期画面](../screenshots/mamp-import-ja.png)

*MAMP の MySQL が停止していることを確認し、検出された WordPress サイトを選ぶか「別のフォルダを選択…」を使います。*

失敗すると「MAMPからの取り込みを中止しました」が表示されます。検出した MySQL サーバーのバージョン（取得できた場合）、失敗した段階、理由を確認してください。取り込みは元の MAMP データを変更せず、コピーで作業します。作業フォルダが表示された場合は、ローカル環境フォルダの `migration/mamp-*` にある記録を確認してください。コピーの起動に失敗したときは、作成されていればその中の `mysql.log` を確認します。

切り替え後は MAMP の MySQL と Apache を停止しておきます。

## CLI で取り込む

```sh
"$localweb" migrate mamp-site --folder "/path/to/mamp/site" --id my-blog \
  --path blogs/my-blog --php 8.3 --name "My Blog"
```

`--path`、`--php`、`--name` は省略できます。パスと表示名の既定値はサイト ID です。PHP は移行元サイトが対応する系列を選びます。[CLI の準備](setup.md)を済ませ、別のローカル root を使う場合はコマンドの前に `--home` を指定します。

## 取り込み内容と記録

- 停止した MAMP のデータをローカル作業領域にコピーします。MAMP の設定に対応する同梱 MySQLでコピーを一時起動し、TCP を無効にした状態で Unix ソケット経由の SQL ダンプを作ります。MariaDB の専用領域で試験復元し、テーブルや行数を比較します。
- サイトのドットファイル、uploads、権限を保ってローカル作業領域にコピーします。コピー側の `wp-config.php` の DB 設定をローカル設定の読み込みに置き換え、原本をローカル root の `backups/` に保存します。サイト直下の `.wp-config` で始まる隠しファイル（`.wp-config.php.svz` など、拡張子は任意）、`wp-config.php.bak` や `#wp-config.php#` などの設定の退避物と `.git`・`.svn`・`.hg` は、共有先への配置前に移行ジョブの所有者だけがアクセスできる `excluded-configs/` に退避します。完了画面と `excluded-configs.json` には直下の項目名だけを示します。設定を書き換えたコピーをデータ保存フォルダの `htdocs/` に配置し、WordPress として登録します。
- 移行元の `home` から URL パスを求め、パスが変わる場合はコピー側の `.htaccess` の WordPress ブロック内だけで `RewriteBase` と `RewriteRule` の置換先を調整します。変更前のファイルをローカル root の `backups/` に保存し、変更内容とブロック外に残った旧パスの警告を移行ジョブの `wp-htaccess.txt` に記録します。ブロック外の `RewriteBase` または `RewriteRule` に旧パスが残ると、完了時に警告します。
- DB の取り込み後にサイトを起動します。WP-CLI で、対象のテーブル接頭辞を持つテーブルの旧 URL を置換します。Markdown リンクの括弧内や CSS の `url('旧URL')` も置換し、移行先の URL が旧 URL の配下でも二重に置換しません。旧パス `/site` に対する `/site's-news` のような兄弟パスは保持します。PHP のシリアライズ値は WP-CLI が再シリアライズします。GUID 列は除外します。置換後の `home` と `siteurl`、トップページ、および公開済み投稿があればそのうち1件のパーマリンクで HTTP 200 を確認します。
- 失敗時は表示された段階と、ローカル root の `migration/mamp-*` にある記録を確認します。`site-import-error.txt`、`original/` 内のダンプと `SHA256SUMS`、`SCHEMA.md`、`*-differences.tsv`、`wp-htaccess.txt`、`wp-search-replace-*.txt` が調査に使えます。アプリは取り込み先に作った登録、フォルダ、DB、アカウント、ローカル設定の後片付けを試みます。

GUI と同梱 CLI の `localweb migrate mamp-site` は同じ自動取り込みを使います。ダンプ前に、移行元の `wp-config.php` の `DB_NAME` と `DB_HOST` を選択した MAMP の DB と接続先に照合します。DB 定数を `wp-config.php` 以外で定義している場合、`WP_CONTENT_DIR` の実効位置を確定できないかサイト外を指す場合、移行元またはコピーの実効コンテンツディレクトリに `db.php` がある場合も中止します。公開前と WP-CLI による URL 置換の各実行前（試行を含む）に、WordPress の実接続が使う DB 名・Unix ソケット・MariaDB のデータ領域・テーブル接頭辞を照合します。停止した場合は、表示された値を比較し、該当する DB 定数、`WP_CONTENT_DIR`、`$table_prefix`、`wp-content/db.php`、`mu-plugins` を確認してください。[WordPress の確認と更新](wordpress.md#wordpress-の確認と更新)

## 段階ごとに実行する

```sh
"$localweb" migrate mamp-inspect
"$localweb" migrate mamp-dump --databases "<database-name>"
"$localweb" migrate mamp-compare --migration "<dump-job-dir>"
"$localweb" migrate mamp-import --migration "<compared-job-dir>" --site my-blog
```

個別手順では、フォルダのコピー、DB 名を揃えた登録、接続設定、起動、URL 置換、動作確認を別途行います。ソースに含まれる補助スクリプト `scripts/migrate-wordpress-single.py`、`scripts/verify-stage2.py`、`scripts/migrate-wordpress-multisite.py` は DB ドロップインを検査し、WordPress で設定を評価した DB 名とソケットを照合します。書き込み前に、WordPress の実接続が返す DB 名・Unix ソケット・MariaDB のデータ領域も、想定するローカルの接続先と照合します。段階 2 の検証は独自の接続切替を行わない標準構成が対象です。その後の WP-CLI や HTTP による書き込みは別の接続を使うことがあるため、書き込み時にも同じ条件が必要です。

保存と複数 Mac での作業は[データのガイド](data-and-sync.md)を参照してください。

## 既存マルチサイトの移行

以下の補助スクリプトは、`localhost` 上の単一ネットワークで、サブディレクトリ方式、メインサイト ID とネットワーク ID が 1、テーブル接頭辞が `wp_` の構成を対象にします。Apache はサイト別の既存設定で `.htaccess` の Rewrite と PHP-FPM を使います。DB には `LOCALWEB_SITE_CONFIG` で指定したローカル設定と Unix ソケットを使います。

WordPress のネットワーク作成画面はポート 80 と 443 以外での新規作成を制限します。この手順は既存ネットワークの DB と設定を移行します。採用するアドレスは隔離コピーで、全サイトのフロント画面、パーマリンク、管理画面、ログイン後の遷移、Cookie を試して決めます。[ネットワークの要件](https://developer.wordpress.org/advanced-administration/multisite/prepare-network/) · [WordPress の移行手順](https://developer.wordpress.org/advanced-administration/upgrade/migrating/)

## 退避と隔離検証

1. MAMP の移行記録でダンプの SHA-256 と鮮度を確認します。必要な場合は停止中の MAMP のデータ領域をコピーしてダンプし、MariaDB で試験復元と比較を行います。上の段階別手順を参照してください。
2. 同期対象外へ `sites.json`、対象の `wp-config.php` と `.htaccess`、ローカル設定、既存 DB の論理ダンプを退避します。共有世代の一覧・mtime・SHA-256 を記録します。退避には DB 認証情報が含まれるため、所有者のみが読めるようにします。
3. 別のローカル root とデータ保存フォルダを用意し、対象の htdocs と移行記録をコピーして以下を試します。PHP 系列ごとに有効なプラグイン・テーマで閲覧とログインを検証します。本番の共有ファイルを書き換える直前に記録と照合し、別の Mac からの更新があれば作業を中断します。

## 登録と URL 置換

`localweb`、`runtime`、`migration`、`record`、`site_id`、`db_name` はそれぞれ使用する CLI、ローカル root、スキーマ比較済みの MAMP 移行記録、ローカルの記録先、サイト ID、移行元の DB 名を指します。ソースのルートで実行します。この例はサイト ID と同じ名前のフォルダと、移行元が対応する PHP 8.3 を使います。Apache を停止し、記録先は所有者専用の空ディレクトリを作成して指定してください。

```sh
"$localweb" --home "$runtime" site add --id "$site_id" --path "$site_id" \
  --kind wordpress --php 8.3 --db-name "$db_name" --multisite-domain localhost:18080
"$localweb" --home "$runtime" site check-htaccess --id "$site_id"
python3 -B scripts/migrate-wordpress-multisite.py configure --cli "$localweb" --home "$runtime" --record "$record" --migration "$migration" --site "$site_id"
"$localweb" --home "$runtime" migrate mamp-import --site "$site_id" --migration "$migration" --keep-database-running
python3 -B scripts/migrate-wordpress-multisite.py inspect --cli "$localweb" --home "$runtime" --record "$record" --migration "$migration" --site "$site_id"
python3 -B scripts/migrate-wordpress-multisite.py plan --cli "$localweb" --home "$runtime" --record "$record" --migration "$migration" --site "$site_id"
```

`configure` は元の設定をローカル `backups/` に退避して DB 定数をローカル設定から読むようにします。`plan` が保存した `search-replace-plan.json` で列別の件数を確認してください。WP-CLI は PHP のシリアライズ済みデータを扱い、URL と `wp_site`・`wp_blogs` のドメイン列を置換します。`apply` は計画を再計算して件数を照合し、置換後にネットワーク、各サイトの URL、GUID を確認してから設定のネットワークドメインを更新します。[wp search-replace の仕様](https://developer.wordpress.org/cli/commands/search-replace/)

```sh
python3 -B scripts/migrate-wordpress-multisite.py apply --cli "$localweb" --home "$runtime" --record "$record" --migration "$migration" --site "$site_id"
"$localweb" --home "$runtime" start "$site_id"
"$localweb" --home "$runtime" status --check-pages
# HTTP でネットワークを確認してから初回世代を保存
"$localweb" --home "$runtime" save "$site_id"
"$localweb" --home "$runtime" stop
```

すべての Mac のサイト用ポートを `multisiteDomain` 内のポートに合わせます。ポート変更は Apache を止めてから設定画面（⌘,）か `ports` で行います。ポートが異なると「要確認」になり、配信が止まります。

## マルチサイト移行の復旧

1. 同期相手との作業を止め、対象の CLI で `stop` を実行します。データ保存フォルダの更新を照合し、競合があれば両方の記録を退避します。
2. 移行自体を取り消す場合は、退避した `sites.json` と対象の `wp-config.php` を戻し、新規に生成したマルチサイトの世代を同期対象外に移します。既存サイトの世代は退避した一覧・SHA-256 と照合します。
3. URL 置換が途中で失敗した場合は、別のローカル root と検証用コピーで原本ダンプからやり直します。以前の完全な世代へ戻す場合は `restore <site> --generation <id>` で検証済み世代を明示します。
