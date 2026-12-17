# ビルド・テスト・梱包

[English](../en/development.md) · [README](../../README.ja.md)

## ビルドと梱包

Apple Silicon Mac でソースのルートを開きます。Swift 6 を含む Xcode または Command Line Tools と、Python 3.9 以降を用意します。既定の出力先は `~/Library/Caches/LocalWebStack/build/` です。ビルド先は同期対象外に置きます。以下は新しい一時ディレクトリを使う例です。

```sh
export LOCALWEB_BUILD_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/localweb-build.XXXXXXXX")"
export LOCALWEB_PREFERENCES_FILE="$LOCALWEB_BUILD_ROOT/test-preferences.json"
scripts/swiftpm.sh build
scripts/swiftpm.sh test
scripts/swiftpm.sh build -c release -debug-info-format none
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s Tests/ReleaseScriptsTests
scripts/package-app.sh
```

試験では `LOCALWEB_PREFERENCES_FILE` に、一時ローカル root の外にある書き込み可能なファイルパスを指定します。GUI と CLI はこのファイルを共有します。GUI を試す場合は `open -n --env LOCALWEB_PREFERENCES_FILE=/path/to/test-preferences.json` で渡します。切り替えの確認では、一時ローカル root を初期化してテスト用ファイルの `active` に `file:///…` 形式の URL を指定し、`LOCALWEB_HOME` は指定しません。

Release ビルドと Python 試験には、同じビルドルートを使います。Python 試験で Release バイナリを検査するためです。梱包は ad-hoc 署名付きのアプリと ZIP を `dist/` に作ります。梱包時に ZIP を検証し、個別の ZIP を確認する場合は以下を実行します。検証は ZIP を展開し、バンドル構造、署名、リソース、GUI と CLI の版を確認します。GUI のソースがある場合はヘルプと翻訳ファイルをバイト単位で比較します。CLI や検証スクリプトはローカルソケットを使うため、制限環境ではソケットを許可してください。

サービスを実際に起動する試験は、既定では `/tmp` 配下に一時フォルダを作ります。場所を変える場合は、既存フォルダの短い絶対パスを `LOCALWEB_SERVICE_TEST_DIR` に指定します。

```sh
scripts/verify-app-zip.sh "/path/to/archive.zip"
```

安定版のビルド番号の末尾に 1〜999 を加えるには `scripts/package-app.sh --build-revision N` を使います。版・タグ・ZIP 名は同じです。ZIP を個別に検証する場合は `LOCALWEB_BUILD_REVISION=N` を付けて検証スクリプトを実行します。

## 表示言語を追加する

1. `Sources/LocalWebStack/Resources/<言語>.lproj/` に GUI 用の `Localizable.strings` と `index.html` を追加します。Core と CLI 用の `Localizable.strings` は `Sources/LocalWebCore/Resources/<言語>.lproj/` に追加します。英語版と同じキーと位置指定付きの書式指定子を使い、ヘルプの `<html lang="…">` に言語コードを指定します。
2. `Sources/LocalWebCore/Localization.swift` の `Localization.selectLanguage` に言語コードを追加します。英語は引き続きフォールバックとして使います。`Package.swift` の `defaultLocalization` と `Info.plist` の `CFBundleDevelopmentRegion` は `en` のままにします。
3. `scripts/package-app.sh` が生成する `CFBundleLocalizations` と、`scripts/release_metadata.py` の `SUPPORTED_LANGUAGES` に同じ言語を追加します。梱包時に GUI 用の翻訳とヘルプをアプリ本体の `Contents/Resources/<言語>.lproj/` にコピーします。Core と CLI の翻訳は SwiftPM が生成した `LocalWebStack_LocalWebCore.bundle` に入ります。
4. `Tests/LocalWebCoreTests/LocalizationTests.swift`、`Tests/LocalWebStackTests/PresentationTests.swift`、`Tests/ReleaseScriptsTests/test_localization.py` の言語選択と梱包検査の期待値を更新します。Swift と Python の試験、梱包、ZIP 検証を実行し、アプリ別の言語設定で GUI とヘルプを確認します。
5. 日英の初回設定ガイドと同梱ヘルプにある表示言語の案内を更新します。

## 統合検証

段階 2 の検証スクリプト `scripts/verify-stage2.sh` は `/usr/bin/python3` を直接起動します。`Path.is_relative_to()` を使うため、Python 3.9 以降が必要です。

実環境から分離した入力を用意します。検証には、`scripts/swiftpm.sh test` で構築したデバッグ CLI、検証対象の formula、空いているローカルポートが必要です。

段階 1 では PHP 8.2、8.3、8.6 を使います。段階 2 では PHP 8.3 と 8.6、WP-CLI、検証用に用意した WordPress サイトの初回保存世代を使います。サイトは PHP 8.3 で動作する単一サイトで、サイト ID とフォルダ名を揃えます。コピー元の `wp-config.php` には、アプリが生成するローカル DB 設定を読み込ませます。`LOCALWEB_HOME` にローカル root、`LOCALWEB_SHARED_ROOT` にデータ保存フォルダ、`LOCALWEB_SITE_ID` にサイト ID を指定します。検証スクリプトは段階 2 の試験データを元のデータとは別のフォルダに作成します。

段階 2 ではコピー元とコピー直後に `wp-content/db.php` のあるサイトを拒否します。同じ Mac 上の試験ディレクトリに共有先と、2 台分を模したローカル root（`home-a` と `home-b`）を作ります。各ローカル root で、WP-CLI で評価した `DB_NAME`・`DB_HOST` と実効コンテンツディレクトリの DB ドロップインの有無を確認します。同じ WP-CLI プロセスで WordPress の DB 層を読み込み、`SELECT DATABASE(), @@socket, @@datadir` の結果を、登録 DB 名と、そのローカル root の MariaDB ソケットとデータ領域に照合します。一致した場合だけ、管理者作成などの操作に進みます。

段階3は合成 PHP/PDO サンプルとダミー待受を使います。検証用データは `~/Documents/LocalWeb-verify/` に作成します。

複数の Mac を使う検証では、自分で梱包した ZIP からの初回起動、検証用データ保存フォルダの同期、保存した DB 世代の復元、両 Mac の同期完了を待った往復引き継ぎを確認します。

```sh
scripts/verify-stage1.sh
scripts/verify-stage2.sh
scripts/verify-stage3.sh
```

## 公開候補の書き出し

ソースのルートで実行します。出力先は、データ保存フォルダと同期ストレージの外の未作成のパスを指定します。検出できないデータ保存フォルダや同期フォルダは `LOCALWEB_SHARED_ROOT` または `LOCALWEB_SYNC_ROOT` に指定します。追跡ファイルが公開用マニフェスト `scripts/public-files.txt` にないと、書き出しのテストが失敗します。

```sh
scripts/export-public.sh "/path/to/new-public-candidate"
```

公開前に JSON のファイル一覧と内容を確認します。書き出しはファイル名と本文を非公開情報のパターンと照合し、本文の一致箇所はファイル名と行番号を表示します。候補だけを検証するときは同期対象外の別のディレクトリにコピーし、新しいビルドルートを指定して、コピーからビルド・試験・梱包・ZIP 検証を繰り返します。
