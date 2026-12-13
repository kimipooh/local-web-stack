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
- MAMP からの取り込みには、MAMP に同梱されている MySQL を使用します。macOS 版 MAMP 7.6 で取り込みを試しました。取り込みの可否は MySQL の構成やサイトによって異なります。[移行の要件](mamp-migration.md#対象と準備)を参照してください。

詳しくは[Local Web Stack 1.2.0 の要件](setup.md#local-web-stack-120-の要件)、[WordPress 展開時のメモリ不足](setup.md#wordpress-展開時のメモリ不足)を参照してください。

## 4. アプリを開いて保存先を選ぶ

`Local Web Stack.app` を開き、ダッシュボードの「データ保存フォルダを選択…」を押します。1 台で使う場合は、`~/LocalWebData` など同期しないローカルフォルダを選びます。アプリを置いた場所とは別のフォルダです。空のフォルダを選ぶと初期構成が作られます。

![データ保存フォルダの設定を促す初回起動画面](../screenshots/first-launch-ja.png)

*「データ保存フォルダを選択…」を押し、この Mac のデータ保存フォルダを設定します。*

起動が止まった場合は[アプリを開く](setup.md#アプリを開く)を参照してください。保存先の共有と各 Mac のローカル環境については[データ保存フォルダとローカル root](setup.md#データ保存フォルダとローカル環境フォルダローカル-root)を参照してください。

ローカル環境フォルダは既定の `~/Documents/LocalWeb` のまま始めます。[フォルダの設定](setup.md#ローカル環境フォルダを切り替える)

## 5. ダッシュボードを確認する

フォルダを選んだ後、「データ保存フォルダを選択…」ボタンの代わりに「サイト」の一覧が表示されれば導入完了です。目的に合わせて次のガイドへ進んでください。

- [静的サイト・PHP サイト](sites.md)
- [CMS の手動導入](cms.md)
- [WordPress の作成・削除](wordpress.md)
- [MAMP からの移行](mamp-migration.md)

![サービスとサイト一覧を表示したダッシュボード](../screenshots/dashboard-ja.png)

*設定後、ダッシュボードに「サイト」の一覧が表示されたことを確認します。この画面例では MariaDB が停止中ですが、通常は WordPress サイトを起動すると MariaDB も起動します。*

元の Mac で「起動と停止」の「停止してDBを保存」を押すかアプリを通常終了し、保存結果を確認します。保存済み世代と同じ DB は新しい世代を作りません。保存結果に共有に保存していないことが表示された場合は、ローカルの退避先を確認します。同期アプリで両方の Mac の同期完了を確認し、次の Mac で一覧からサイトを選び、対象名つきの起動ボタンを押します。条件を満たすと、ローカル DB を退避して共有の最新版で起動します。分岐した履歴を確認できる状態では、対象サイトの選択時または「起動」時に開く画面で採用する世代を確認します。[バックアップと複数 Mac での共有](data-and-sync.md#バックアップと複数-mac-での共有)を参照してください。

ソースからのビルドは[開発ガイド](development.md#ビルドと梱包)を参照してください。
