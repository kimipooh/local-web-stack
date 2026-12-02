# WordPress

[English](../en/wordpress.md) · [README](../../README.ja.md)

## WordPress を新規作成する

[初回設定](setup.md)に従って WP-CLI を導入します。htdocs を配信している場合は停止します。

ダッシュボードで「サイトを追加…」を押し、「WordPress」を選びます。サイト ID を入力します。「PHP 系列」では WordPress と使用予定のテーマ・プラグインに対応する系列を選びます。「管理者ユーザー名」「管理者メールアドレス」「管理者パスワード」を入力します。データ保存フォルダの `htdocs/` 配下で「新規作成」または「既存フォルダ」を選びます。既存フォルダを使う場合は、空のフォルダを選びます。

![WordPress と管理者情報の入力欄を表示したサイト追加画面](../screenshots/add-site-ja.png)

*「WordPress」と「PHP 系列」を選び、管理者情報を入力します。*

アプリは作成時に WordPress をダウンロードします。「作成」を押す前に[選択した PHP CLI の主 php.ini を確認し、展開に必要なメモリ上限を設定](setup.md#wordpress-展開時のメモリ不足)します。「作成」を押した後、サイト詳細で「起動」を押し、サイト URL の `/wp-admin/` にログインします。

先に[同梱 CLI](setup.md#同梱-cli-と初回確認)を設定します。`php_series` には選択した導入済みの系列を、`admin_email` には管理者メールアドレスを指定します。

```sh
"$localweb" site create --id blog --kind wordpress --php "$php_series" --admin-user admin \
  --admin-email "$admin_email" --admin-password-stdin < /path/to/password-file
```

パスワードは自分だけが読めるファイルから標準入力で渡します。CLI での作成は日本語が既定です。別の言語には `--locale` を指定します。

## 作成失敗後に再試行する

WP-CLI が WordPress を展開する際、PHP CLI の `memory_limit` が 128M だと不足することがあります。2026-11-28 に WP-CLI 2.12.0 の日本語版 `core download` 単独試験を行い、PHP 8.3.37 と 8.5.13 で不足を再現しました。PHP 8.6.0 では 128M でのダウンロードと展開のみを試し、どちらも成功しました。8.6.0 での PHP 配信、WordPress の作成、ログインは未検証です。再試行の前に[主 php.ini の設定手順](setup.md#wordpress-展開時のメモリ不足)に従い、対象ファイルと上限を確認して 256M 以上にします。アプリの WP-CLI は `conf.d` と共有の `config/php.ini` を読み込みません。主ファイルの変更は、この Mac で同じ系列を使うほかの PHP CLI や PHP-FPM にも及びます。アプリの PHP-FPM はその後に共有の `config/php.ini` を読み込みます。

分離環境で PHP 8.5.13 を使い、WP-CLI だけを 256M にすると、Local Web Stack 0.9.2 による WordPress 7.1.5（ja）の作成と管理画面へのログインが通りました。展開に対する効果は、別途 `-d memory_limit=256M` を指定した WP-CLI のダウンロード単独試験で確認しました。アプリの試験時は主 `php.ini` を変更していません。

ダウンロードは DB 作成より前で、サイト登録は最後です。DB の準備を始めた後に失敗した場合、アプリは今回作った DB、アカウント、接続設定、ローカル状態の後片付けを試みます。アプリが作ったフォルダはローカル root の `backups/failed-*` への退避を試み、ボリュームをまたぐ場合はゴミ箱を使います。既存フォルダとそこに展開したファイルは残します。エラー、後片付けの失敗や退避先の表示、配置先のフォルダ、サイト一覧を確認します。目的の ID と DB 名が空いていることを確認し、新規または空のフォルダで再試行します。使用中なら表示された競合を解消するか、別の ID とフォルダを選びます。必要なデータは保管してください。

## 既存の WordPress を登録する

既存サイトをデータ保存フォルダの `htdocs/` 配下に置きます。既存サイトに対応する PHP 系列を指定して登録します。ファイル登録で DB は取り込まれません。MAMP からは[移行ガイド](mamp-migration.md)、Local Web Stack の保存世代がある場合は[保存と復元](data-and-sync.md)を参照します。手動登録後に起動する前に、設定が意図したローカル DB を参照しているか確認します。

```sh
"$localweb" site add --id my-blog --path my-blog --kind wordpress --php 8.3 --db-name my_blog
```

## WordPress の確認と更新

元の Mac でダッシュボード上部の「停止」を押すかアプリを通常終了し、保存結果を確認します。保存済み世代と同じ DB は新しい世代を作りません。保存結果に共有に保存していないことが表示された場合は、ローカルの退避先を確認します。同期アプリで両方の Mac の同期完了を確認し、次の Mac で通常の「起動」を使います。条件を満たすと、ローカル DB を退避して共有の最新版で起動します。分岐した履歴を確認できる状態では、対象サイトの選択時または「起動」時に開く画面で採用する世代を確認します。[バックアップと複数 Mac での共有](data-and-sync.md#バックアップと複数-mac-での共有)を参照してください。

MAMP から取り込んだサイトや既存フォルダを登録したサイトは、起動後に WordPress 本体・プラグイン・テーマの版を確認して更新します。管理者として `/wp-admin/` にログインし、「ダッシュボード」→「更新」で現在の版と更新候補を確認します。「プラグイン」と「外観」→「テーマ」でも各項目の版を確認できます。マルチサイトではネットワーク管理画面の「更新」を開きます。

WP-CLI を使う場合は、アプリでサイトを起動し、選択した系列の PHP で Homebrew の `wp` を実行します。以下は標準の `php` の例です。`php_formula`、`site_dir`、`site_config` を実際の formula、WordPress フォルダ、接続設定ファイルに置き換えてください。接続設定ファイルは各 Mac のローカル root にある `config/db-<サイトID>.php` です。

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

## WordPress を削除する

[サイトの削除手順](sites.md#サイトを削除する)に従います。フォルダは既定で保持されます。WordPress を新規作成し直すには空のフォルダが必要です。
