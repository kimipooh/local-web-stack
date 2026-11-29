# Local Web Stack

[English](README.md) · 日本語

手元の Mac で Web サイトや WordPress プラグインをテストすることが多く、これまでいくつかのローカル開発環境を使ってきました。私の用途では使わない機能も多かったので、自分の作業に合った環境を作りました。Web サーバーや PHP、データベースには Homebrew で導入できるツールを使い、Local Web Stack 本体はできるだけシンプルにしています。

Local Web Stack は、Mac 上で Apache、PHP-FPM、MariaDB を使ってローカルの Web 開発環境を管理します。サイトごとに PHP 系列を選び、WordPress の作成や DB の世代保存、複数の Mac での作業ができます。

## データ保存フォルダとローカル環境

初回設定でデータ保存フォルダを選びます。このフォルダには、サイトファイル（`htdocs/`）、サイト登録情報（`sites.json`）、Apache と PHP の共有設定（`config/`）、保存済みの DB 世代（`db-dumps/`）が入ります。複数の Mac で使う場合は、このフォルダをオンラインストレージなどの同期対象に置きます。

稼働用 DB、ログ、実行用設定、バックアップは、各 Mac のローカル環境フォルダに残ります。既定は `~/Documents/LocalWeb` です。同期対象外に置いてください。［設定…］（⌘,）でデータ保存フォルダを選び直したり、ローカル環境フォルダの切り替えを予約したりできます。切り替えは次回起動時にサービスの停止を確認できれば適用されます。[フォルダの設定](docs/ja/setup.md#データ保存フォルダとローカル環境フォルダローカル-root)と[ローカル環境フォルダの切り替え](docs/ja/setup.md#ローカル環境フォルダを切り替える)を参照してください。

別の Mac で WordPress サイトの作業を再開するには、最初の Mac で「停止して保存」を押して DB 世代を保存します。両方の Mac で同期が完了してから、別の Mac でサイトを起動します。同期されるのはサイトファイル、登録情報、共有設定、保存済みの DB 世代です。共有履歴が正常で最新世代が一つなら、ローカル DB がない場合や、ローカルに未保存の変更がなく共有の世代がローカル世代の続きである場合に復元できます。履歴が分岐した場合は、履歴を確認して復元する世代を選びます。[DB 世代の保存と復元](docs/ja/data-and-sync.md#db-世代の保存と復元)を参照してください。

```mermaid
flowchart LR
    subgraph M1["最初の Mac"]
        L1["ローカル環境フォルダ<br/>既定：~/Documents/LocalWeb<br/>同期対象外・この Mac に残る<br/>稼働用 DB、ログ、<br/>実行用設定、バックアップ"]
        D1["データ保存フォルダ<br/>htdocs/ · sites.json<br/>config/ · db-dumps/"]
    end
    subgraph M2["別の Mac"]
        D2["データ保存フォルダ<br/>同期されたコピー"]
        L2["ローカル環境フォルダ<br/>同期対象外・この Mac に残る<br/>稼働用 DB、ログ、<br/>実行用設定、バックアップ"]
    end
    L1 -->|"停止して保存：<br/>DB 世代を保存"| D1
    D1 <-->|"同期フォルダ<br/>（オンラインストレージ等）"| D2
    D2 -->|"サイトを起動：<br/>条件を満たせば<br/>DB 世代を復元"| L2
```

## 動作環境

Apple Silicon、macOS 13 以降、Homebrew が必要です。新規セットアップでは Apache、MariaDB 11.8、PHP-FPM を用意します。WordPress の新規作成や MAMP からの取り込みには WP-CLI、MAMP からの取り込みには MySQL 8.0.46 も必要です。詳細は[アプリの要件](docs/ja/setup.md#アプリの要件)を参照してください。

新規セットアップでは Homebrew の標準 PHP を `brew install php` で導入し、サイトと互換性のある系列を選びます。[導入の詳細](docs/ja/setup.md#依存ソフトと-php-系列)

## 入手方法

Apple Silicon（arm64）向けのビルド済みアプリは、GitHub Releases から ZIP をダウンロードしてください。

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
