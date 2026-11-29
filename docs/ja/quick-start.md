# クイックスタート

[English](../en/quick-start.md) · [README](../../README.ja.md) · [詳しいセットアップ](setup.md)

## 1. Mac を確認する

Apple Silicon Mac と macOS 13 以降が必要です。

## 2. アプリを入手する

Apple Silicon（arm64）向けのビルド済みアプリは、GitHub Releases から ZIP をダウンロードしてください。ZIP を展開し、`Local Web Stack.app` を `/Applications/` または `~/Applications/` に移動します。

## 3. 必要なソフトを用意する

Homebrew がない場合は[公式の導入手順](https://brew.sh/ja/)に従ってインストールします。ターミナルで次を実行します。

```sh
brew install httpd mariadb@11.8
brew install php
```

- WordPress の作成・取り込みには WP-CLI が必要です。`brew install wp-cli` を実行します。
- MAMP からの取り込みには MySQL 8.0.46 が必要です。[移行の要件](mamp-migration.md#対象と準備)を参照してください。

詳しくは[依存ソフトと PHP 系列](setup.md#依存ソフトと-php-系列)、[アプリの要件](setup.md#アプリの要件)、[WordPress 展開時のメモリ不足](setup.md#wordpress-展開時のメモリ不足)を参照してください。

## 4. アプリを開いて保存先を選ぶ

`Local Web Stack.app` を開き、ダッシュボードの「データ保存フォルダを選択…」を押します。1 台で使う場合は、`~/LocalWebData` など同期しないローカルフォルダを選びます。アプリを置いた場所とは別のフォルダです。空のフォルダを選ぶと初期構成が作られます。

起動が止まった場合は[アプリを開く](setup.md#アプリを開く)を参照してください。保存先の共有と各 Mac のローカル環境については[データ保存フォルダとローカル root](setup.md#データ保存フォルダとローカル-root)を参照してください。

ローカル環境フォルダは既定の `~/Documents/LocalWeb` のまま始めます。[フォルダの設定](setup.md#ローカル環境フォルダを切り替える)

## 5. ダッシュボードを確認する

フォルダを選んだ後、「データ保存フォルダを選択…」ボタンの代わりに「サイト」の一覧が表示されれば導入完了です。目的に合わせて次のガイドへ進んでください。

- [静的サイト・PHP サイト](sites.md)
- [CMS の手動導入](cms.md)
- [WordPress の作成・削除](wordpress.md)
- [MAMP からの移行](mamp-migration.md)

ソースからのビルドは[開発ガイド](development.md#ビルドと梱包)を参照してください。
