# 導入と初回設定

[English](../en/setup.md) · [README](../../README.ja.md)

<a name="入手と起動"></a>

## アプリの入手と移動

Apple Silicon（arm64）向けのビルド済みアプリは、GitHub Releases から ZIP をダウンロードしてください。ZIP を展開し、`Local Web Stack.app` をアプリケーションフォルダ（`/Applications/`）またはホームフォルダ内の `Applications` フォルダ（`~/Applications/`）に移動します。

ソースからビルド・梱包する場合は、[開発ガイド](development.md)を参照してください。

## Local Web Stack 1.3.0 の要件

Apple Silicon Mac、macOS 13 以降、[Homebrew](https://brew.sh/ja/) が必要です。新規セットアップでは次のコマンドで Apache、MariaDB 11.8、標準の PHP を導入します。WordPress の新規作成と MAMP からの取り込みには、`brew install wp-cli` で WP-CLI も導入します。Homebrew は `wp-cli` の依存として標準の `php` も導入します。

```sh
brew install httpd mariadb@11.8
brew install php
```

### Apache と MariaDB

- **Apache** は Homebrew 標準の `httpd`（Homebrew 配下の `opt/httpd/bin/httpd`）を使います。パッチ版の固定やアプリ内で版を選ぶ機能はありません。`brew upgrade httpd` で更新できます。動作確認していない将来版の互換性は保証しません。
- **MariaDB** は、DB を使うサイト向けに `mariadb@11.8` を指定しています。`brew upgrade mariadb@11.8` で 11.8 系内のパッチを更新できます。12 系などを導入しても、アプリが使う系列は切り替わりません。系列の変更にはアプリ側の対応と、既存 DB・SQL ダンプの移行検証が必要です。

### PHP 系列の選択と更新

アプリは Homebrew の `opt/` にある `php` と `php@<メジャー>.<マイナー>`（例: `php@8.2`、`php@8.3`、`php@8.4`、`php@8.5`、`php@8.6`）を検索します。実行可能な PHP CLI が返すメジャー・マイナーバージョンで系列を判定し、配信に使う PHP-FPM は CLI と同じ完全なバージョンを返す必要があります。WordPress の新規作成には、WP-CLI と選択した系列の PHP CLI を使います。

サイトや CMS に合う系列を Homebrew で導入・更新します。標準の `php` は `brew upgrade php` で更新でき、8.5 系を併用する場合は、たとえば `brew install php@8.5` で導入し、`brew upgrade php@8.5` で更新します。必要に応じてダッシュボードの「PHP を再検出」を押し、「サイトを追加…」やサイト詳細の「PHP 系列」で、検出された配信可能な系列からサイトごとに選びます。同梱 CLI では `--php` で指定できます。サイト作成時に系列を省略すると、配信に使える 8.6 を優先し、使えない場合は配信に使える最新系列を選びます。[サイト作成例](sites.md#サイトの作成と起動)

### MAMP 取り込み用の MySQL

MAMP からの取り込みには、MAMP に同梱されている MySQL を使用します。macOS 版 MAMP 7.6 での取り込み試行実績があります。取り込みの可否は MySQL の構成やサイトによって異なります。取り込み元に対応する同梱 MySQL で DB のコピーを一時起動し、MariaDB に移すための SQL ダンプを作ります。「環境診断」や `localweb doctor` に表示される `mysql@8.4` は Homebrew の導入状況を示す診断項目です。[MAMP 取り込みの対象と準備](mamp-migration.md#対象と準備)

## アプリを開く

依存ソフトを導入したら、`Local Web Stack.app` を開きます。

配布アプリは ad-hoc 署名済みで、Apple の公証を受けていません。macOS が初回起動を止めた場合は、入手元を確認し、[Apple の手順](https://support.apple.com/ja-jp/102445)に従ってください。「システム設定」→「プライバシーとセキュリティ」に「このまま開く」が表示されていれば選択します。

サービスはアプリが起動します。

## PHP と WordPress の公式互換性

PHP 8.6 は 2028-12-31 まで通常サポート、2030-12-31 まで重大なセキュリティ修正を受けられます。PHP 8.5 は 2027-12-31 まで通常サポート、2029-12-31 まで重大なセキュリティ修正を受けられます。PHP 8.2 のセキュリティサポートは 2026-12-31 までです。[PHP のサポート期間](https://www.php.net/supported-versions.php)

WordPress Core の公式互換表では、WordPress 6.9、7.0、7.1 の PHP 8.5 欄はいずれも **Y** です。PHP 8.5 は WordPress 6.9 で「beta support」として導入され、Core チームは 2026 年 5 月にこの区分名を廃止しました。2026-11-28 の確認時点では PHP 8.6 の欄はありません。テーマとプラグインは個別に確認してください。[WordPress の互換表](https://make.wordpress.org/core/handbook/references/php-compatibility-and-wordpress-versions/)

## WordPress 展開時のメモリ不足

WP-CLI が WordPress を展開する際、PHP CLI の `memory_limit` が 128M だと不足することがあります。

アプリと同じく追加 ini の読み込みを止めて、選択した系列の主ファイルと上限を確認します。以下は標準の `php` の例です。別系列では、両方のコマンドで `--prefix` の後の `php` を `php@8.5` などの対象 formula に置き換えます。

```sh
PHP_INI_SCAN_DIR= "$(brew --prefix php)/bin/php" --ini
PHP_INI_SCAN_DIR= "$(brew --prefix php)/bin/php" -r 'echo ini_get("memory_limit"), PHP_EOL;'
```

WordPress を作る前に、**Loaded Configuration File** に表示された主ファイルで `memory_limit` を `256M` 以上に設定し、上限をもう一度確認します。アプリの WP-CLI は `conf.d` と共有の `config/php.ini` を読み込みません。主ファイルの変更は、この Mac で同じ系列を使うほかの PHP CLI や PHP-FPM にも及びます。アプリの PHP-FPM はその後に共有の `config/php.ini` を読み込みます。

作成に失敗した後は、[作成失敗後に再試行する](wordpress.md#作成失敗後に再試行する)の手順に従ってください。

<a name="データ保存フォルダとローカル-root"></a>

## DB 管理

phpMyAdmin は `brew install phpmyadmin` で導入できます。PHP-FPM の導入後は「PHP を再検出」で候補を更新し、「DB 管理」の「詳細…」で系列を選びます。[DB 管理](sites.md#db-admin)

phpMyAdmin 5.2.3 の公式要件は PHP 7.2.5 以上です。5.2.3 のリリースノートには PHP 8.4／8.5 の一部の非推奨警告への対応が記載されています。[公式要件](https://docs.phpmyadmin.net/en/release_5_2_3/require.html) · [リリースノート](https://www.phpmyadmin.net/news/2025/10/8/phpmyadmin-523-is-released/)

⌘Q またはアプリメニューから終了すると、画面上部に「終了を準備中…」と表示されます。保存対象がある場合は「DB の保存を準備中…」と表示されます。保存が始まると「DB を保存中…」に変わり、分かる場合は対象サイト名も表示します。保存対象がなければサービス停止へ進みます。

## データ保存フォルダとローカル環境フォルダ（ローカル root）

ダッシュボードで「データ保存フォルダを選択…」を押します。設定画面（「Local Web Stack」→「設定…」または ⌘,）から指定する場合は「フォルダーを選択…」を押します。空のフォルダを選ぶとアプリが初期化します。

**データ保存フォルダ**は、CLI の `init --shared-root <dir>` で `--shared-root` に指定するフォルダです。直下の `htdocs/` にサイトファイル、`config/` に Apache と PHP の共通設定、`sites.json` にサイト登録、`db-dumps/` に DB の保存世代を置きます。

1 台で使う場合は、同期しないローカルフォルダを選びます。選択したフォルダのサイト登録がダッシュボードに表示されます。データ保存フォルダの共有と端末の切り替えは、[データの保存・復元・共有](data-and-sync.md)を参照してください。

各 Mac の**ローカル環境フォルダ**（ローカル root）には、稼働中の DB、ログ、ソケット、実行用設定、バックアップが入ります。既定の場所は `~/Documents/LocalWeb` です。同期対象外に置きます。Unix ソケットのパスが長すぎると表示されたら、パスの短いローカル環境フォルダを選んで再試行してください。

![データ保存フォルダとローカル環境フォルダを表示した設定画面](../screenshots/settings-ja.png)

*設定画面でデータ保存フォルダと「ローカル環境フォルダ」を選びます。*

### ローカル環境フォルダを切り替える

1. 「Local Web Stack」メニューの「設定…」（⌘,）かダッシュボードの「設定」ボタンを使い、「ローカル環境フォルダを選択…」で空のフォルダか既存のローカル環境を選びます。データ保存フォルダと重ならない、短く書き込み可能なパスを使います。
2. 「現在のフォルダ」と「次回起動時に切り替わるフォルダ」を確認します。現在のフォルダを使い続けるには「切り替えを取り消す」を押します。
3. アプリを通常どおり終了すると、DB を保存してサービスを停止します。アプリを開き直した際、CLI や別のインスタンスで起動したサービスなどが残っている場合や、停止を確認できない場合は、理由が表示され、切り替えは保留されます。

空のフォルダを選んだ場合は、再起動後にデータ保存フォルダを選び直します。共有サイトは保存済みの DB 世代から使います。既存のローカル環境では、その環境の `config/local.json` に記録されたデータ保存フォルダ（`sharedRoot`）を使います。DB、設定、ログ、バックアップは元のフォルダに残ります。元に戻すには、以前のフォルダを選び直してアプリを開き直します。

### フォルダの選択順

- GUI は `LOCALWEB_HOME`、GUI 起動時に確定した設定、`~/Documents/LocalWeb` の順に使います。
- CLI はコマンドの前に置く `--home <dir>`、`LOCALWEB_HOME`、GUI 起動時に確定した設定、`~/Documents/LocalWeb` の順に使います。保留中の設定は GUI の起動時に切り替えが完了してから適用されます。

一時的にフォルダを指定して GUI を起動するには、次のコマンドを使います。`LOCALWEB_HOME` を指定した起動では設定画面からの切り替えは無効になります。

```sh
open -n --env LOCALWEB_HOME="/path/to/local-runtime" "/path/to/Local Web Stack.app"
```

起動中のアプリには `--env` が反映されないため、`-n` で新しいインスタンスを開きます。

## 表示言語・ヘルプ・診断

「必要なソフトを確認…」と「診断」で設定を確認します。サービス欄の Apache と MariaDB には、この Mac でアプリが使うバイナリの版が表示されます。既定のポートはサイト用が `18080`、ヘルスチェック用が `18079` です。[空の PHP サイト](sites.md#サイトの作成と起動)を作り、URL を開いて初回の動作を確認します。

共有ダンプとこの Mac の復元前バックアップの件数・容量は設定で確認できます。[保持件数と整理の手順](data-and-sync.md#ダンプと復元前バックアップの保持)を参照してください。

ポートを変更する場合は Apache を停止し、設定画面（⌘,）でサイト用とヘルスチェック用のポートを入力して「ポートを適用」を押します。

ダッシュボードの「ヘルプ」またはヘルプメニューの「Local Web Stack のヘルプ」（⌘?）から、オフラインの HTML ヘルプを開けます。目次から各手順へ移動でき、データ保存フォルダと各 Mac の関係を図で確認できます。アプリメニューの「Local Web Stack について」には、アプリのバージョン、ビルド番号、著作者が表示されます。

表示には、macOS の優先する言語のうち最初に見つかった日本語または英語を使います。どちらもない場合は英語になります。「システム設定」→「一般」→「言語と地域」→「アプリケーション」で Local Web Stack を追加し、言語を選ぶとアプリとヘルプの表示言語を個別に指定できます。変更後はアプリを開き直してください。

「必要なソフトを確認…」では Homebrew、Apache、MariaDB、登録サイトまたは Apache＋PHP モードの PHP 系列を確認します。ローカルタグと formula の情報を使い、版を比較できる場合は更新を表示します。WP-CLI、WordPress、MAMP、セキュリティ修正は別に確認してください。情報が古ければ `brew update` を実行して画面を開き直します。更新したい formula には、画面に表示された更新コマンドを使います。

## 同梱 CLI と初回確認

CLI の出力は macOS の優先言語に従います。`status --json` に含まれる診断メッセージは常に日本語です。CLI でフォルダを指定する場合は[フォルダの選択順](#フォルダの選択順)を参照してください。各 Terminal セッションで `localweb` に同梱の実行ファイルを設定します。HTTP とヘルスチェックのポートは Apache 停止中に変更します。アプリ用に Homebrew のサービスを別途起動する必要はありません。

```sh
localweb="/path/to/Local Web Stack.app/Contents/MacOS/localweb"
"$localweb" --help
"$localweb" --version
"$localweb" init --shared-root /path/to/shared
"$localweb" ports --site 18080 --health 18079
"$localweb" doctor
"$localweb" php list --reload
```

## アプリの入れ替え

**サイトの削除や同名サイトの競合解決が中断している間は、アプリや CLI を旧版に戻したり、旧版で保管庫を操作したりしないでください。** 1.2.0 では、現行版が記録した専用 DB の削除、保留ダンプのある削除、単一 PHP ファイルのサイトの削除、完全バックアップ付きの削除は再開できません。また、競合解決の中断記録を認識できない場合があります。旧版の保管庫操作では、復旧に必要な世代でも保護を解除したり削除したりできてしまいます。入れ替える前に、同じバージョンで画面の案内に従って復旧を完了してください。

「起動と停止」の「停止」または「停止してDBを保存」を押し、アプリを終了します。新しい ZIP を展開し、`/Applications/` または `~/Applications/` の `Local Web Stack.app` を入れ替えてから開きます。データ保存フォルダと各 Mac のローカル root はそのまま使えます。`LOCALWEB_HOME` を使う場合は同じパスを指定します。

## トラブルシューティング

- データ保存フォルダを移動する場合は、この Mac のサービスを停止してから、`htdocs` と `sites.json` を含むデータ保存フォルダ全体を移動します。共有している場合は、移動後の同期が完了するまで待ちます。移動前のパスがなくなったことを確認し、「Local Web Stack」メニューの「設定…」（⌘,）→「フォルダーを選択…」で移動先を選びます。CLI では `localweb init --shared-root "<移動先のパス>"` を実行します。サイト一覧を確認してからサービスを起動してください。
- サービスが「起動失敗」の場合は詳細のエラーとログを確認します。ポート競合なら占有相手を確認し、Apache 停止後に別のポートを指定します。
- サービスが稼働中でサイトだけ「要確認」の場合は、サイトの HTTP 状態、実際に使用された PHP バージョン、プラグインの PHP 要件を確認します。
- `.htaccess` の `php_value` や `php_flag` が検出されたサイトは、値を確認して、FPM が利用できる設定を `.user.ini` 等に移してから起動します。
- 世代が復元できない場合は「診断」で空き容量と DB の系列を確認し、履歴のエラーと同期状態を確認します。
