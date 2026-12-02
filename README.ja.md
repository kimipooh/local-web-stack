# Local Web Stack

[English](README.md) · 日本語

手元の Mac で Web サイトや WordPress プラグインをテストすることが多く、これまでいくつかのローカル開発環境を使ってきました。私の用途では使わない機能も多かったので、自分の作業に合った環境を作りました。Web サーバーや PHP、データベースには Homebrew で導入できるツールを使い、Local Web Stack 本体はできるだけシンプルにしています。

Local Web Stack は、Mac 上で Apache、PHP-FPM、MariaDB を使ってローカルの Web 開発環境を管理します。サイトごとに PHP 系列を選び、WordPress の作成や DB の世代保存、複数の Mac での作業ができます。

## スクリーンショット

![サービスの稼働状況、サイト一覧、WordPress Demo の PHP 系列を表示したダッシュボード](docs/screenshots/dashboard-ja.png)

*サイトの稼働状況を確認し、選んだサイトを停止したり、PHP 系列を切り替えたりできます。詳しくは[静的サイト・PHP サイト](docs/ja/sites.md)を参照してください。*

![WordPress を選択し、PHP 系列と管理者情報の入力欄が表示されたサイト追加画面](docs/screenshots/add-site-ja.png)

*新しい WordPress サイトの PHP 系列を選び、管理者情報を入力できます。詳しくは[サイトの作成と起動](docs/ja/sites.md#サイトの作成と起動)と[WordPress を新規作成する](docs/ja/wordpress.md#wordpress-を新規作成する)を参照してください。*

![データ保存フォルダとローカル環境フォルダを表示した設定画面](docs/screenshots/settings-ja.png)

*データ保存フォルダとローカル環境フォルダを選べます。詳しくは[フォルダの設定](docs/ja/setup.md#データ保存フォルダとローカル環境フォルダローカル-root)を参照してください。*

## データ保存フォルダとローカル環境

初回設定でデータ保存フォルダを選びます。このフォルダには、サイトファイル（`htdocs/`）、サイト登録情報（`sites.json`）、Apache と PHP の共有設定（`config/`）、保存済みの DB 世代（`db-dumps/`）が入ります。複数の Mac で使う場合は、このフォルダをオンラインストレージなどの同期対象に置きます。

稼働用の MariaDB、ログ、実行用設定、バックアップは、各 Mac のローカル環境フォルダに残ります。既定は `~/Documents/LocalWeb` です。同期対象外に置いてください。［設定…］（⌘,）でデータ保存フォルダを選び直したり、ローカル環境フォルダの切り替えを予約したりできます。切り替えは次回起動時にサービスの停止を確認できれば適用されます。[フォルダの設定](docs/ja/setup.md#データ保存フォルダとローカル環境フォルダローカル-root)と[ローカル環境フォルダの切り替え](docs/ja/setup.md#ローカル環境フォルダを切り替える)を参照してください。

別の Mac で WordPress サイトの作業を再開するには、元の Mac でダッシュボード上部の「停止」を押すかアプリを通常終了し、保存結果を確認します。保存済み世代と同じ DB は新しい世代を作りません。共有に新しい世代があり、ローカル DB が変わったか、変更の有無を判定できない場合は共有に保存していないことと、ローカルの退避先を保存結果に表示します。同期アプリで両方の Mac の同期完了を確認し、次の Mac で通常の「起動」を使います。条件を満たすとローカル DB を退避して共有の最新版で起動し、世代と退避先を表示します。分岐した履歴を確認できる状態では、対象サイトの選択時または「起動」時に開く画面で採用する世代を確認します。[DB 世代の保存と復元](docs/ja/data-and-sync.md#db-世代の保存と復元)を参照してください。

```mermaid
flowchart LR
    subgraph M1["最初の Mac"]
        L1["ローカル環境フォルダ<br/>既定：~/Documents/LocalWeb<br/>同期対象外・この Mac に残る<br/>稼働用の MariaDB、ログ、<br/>実行用設定、バックアップ"]
        D1["データ保存フォルダ<br/>htdocs/ · sites.json<br/>config/ · db-dumps/"]
    end
    subgraph M2["別の Mac"]
        D2["データ保存フォルダ<br/>同期されたコピー"]
        L2["ローカル環境フォルダ<br/>同期対象外・この Mac に残る<br/>稼働用の MariaDB、ログ、<br/>実行用設定、バックアップ"]
    end
    L1 -->|"停止または通常終了<br/>DB を保存"| D1
    D1 <-->|"同期アプリで完了を確認"| D2
    D2 -->|"サイトを起動：<br/>条件を満たせば<br/>DB 世代を復元"| L2
```

## 動作環境

Apple Silicon Mac、macOS 13 以降、Homebrew が必要です。新規セットアップでは Apache、MariaDB 11.8、PHP-FPM を用意します。WordPress の新規作成と MAMP からの取り込みには WP-CLI を使います。MAMP からの取り込みには、MAMP に同梱されている MySQL を使用します。macOS 版 MAMP 7.6 で取り込みを試しました。取り込みの可否は MySQL の構成やサイトによって異なります。系列と更新手順は[Local Web Stack 1.0.0 の要件](docs/ja/setup.md#local-web-stack-100-の要件)を参照してください。

## 入手方法

Apple Silicon（arm64）向けのビルド済みアプリは、GitHub Releases から ZIP をダウンロードしてください。アプリは ad-hoc 署名済みで、Apple の公証を受けていません。初回起動が止まった場合は[アプリを開く](docs/ja/setup.md#アプリを開く)を参照してください。

導入は[クイックスタート](docs/ja/quick-start.md)をご覧ください。

ソースからビルドする場合は、[開発ガイド](docs/ja/development.md)を参照してください。

## ガイド

| ガイド | 内容 |
| --- | --- |
| [クイックスタート](docs/ja/quick-start.md) | アプリの導入と初回設定。 |
| <a name="zip-でアプリを入れ替える"></a>[導入と初回設定](docs/ja/setup.md) | 依存ソフト、初回起動、[アプリの入れ替え](docs/ja/setup.md#アプリの入れ替え)。 |
| [静的サイト・PHP サイト](docs/ja/sites.md) | サイト作成・登録、PHP の切り替え、htdocs 配信。 |
| [CMS の手動導入](docs/ja/cms.md) | 空の PHP サイトの準備と CMS の導入。 |
| [WordPress の作成・削除](docs/ja/wordpress.md) | WordPress の作成・登録・更新・削除。 |
| [MAMP からの移行](docs/ja/mamp-migration.md) | 単一サイトの取り込みと既存ネットワークの移行。 |
| [データの保存・復元・共有](docs/ja/data-and-sync.md) | DB 世代の保存・復元と複数 Mac での作業。 |
| [ビルド・テスト・梱包](docs/ja/development.md) | ソースからのビルド、アプリの梱包・検証。 |

## 開発について

Local Web Stack の開発には、Anthropic の Claude Code と、OpenAI の Codex および ChatGPT を活用しました。

## 著作権とライセンス

Copyright © 2026 Kimiya Kitani

[MIT ライセンス](LICENSE)で提供します。
