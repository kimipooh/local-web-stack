# サイトのバックアップと復元

[English](../en/backup.md) · [README](../../README.ja.md) · [DB 世代と複数 Mac での作業](data-and-sync.md)

| 目的 | 操作 | 保存先・戻し先 |
| --- | --- | --- |
| 日々の DB 変更を引き継ぐ | 「停止してDBを保存」または `save demo` | データ保存フォルダの `db-dumps/demo/`。サイトファイルは含みません。 |
| 変更前のサイト一式を残す | `site-backup create` | 既定はこの Mac のローカル環境フォルダ（ローカル root）の `backups/full/` |
| SSD などに単一ファイルを置く | 新しい世代は `create --output`、既存世代は `export` | 指定したファイル。保管庫にも世代が残ります。 |
| ファイルから別のサイトを作る | `import --from` | 空いている登録先。別の Mac でも使えます。 |
| 元のサイトを以前の状態に戻す | `restore --generation`（`site-backup` の下） | 元の Mac の同じサイト。共有ファイルと対象のローカル DB を置き換えます。 |

**完全バックアップは暗号化されません。** 保管庫も書き出したファイルも、アクセスを制限した信頼できる媒体に置いてください。`wp-config.php` の鍵・ソルト、DB 内の利用者情報やパスワードハッシュ、サイトの `.env` にある秘密情報も入り得ます。検査値では作成者を確認できません。信頼できるファイルだけを取り込んでください。

## ターミナルから使う

[初期設定](setup.md)を済ませ、ターミナルで次を実行します。PATH の変更は不要です。アプリが別の場所にあれば、Finder からターミナルにドラッグして実際のパスを確認し、`.app` までの部分を置き換えます。空白があるため引用符を残してください。

```sh
localweb="/Applications/Local Web Stack.app/Contents/MacOS/localweb"
"$localweb" site-backup --help
```

以降は同じターミナルで実行し、`demo` は登録済みサイトの ID に替えます。完全バックアップの操作は CLI で行います。取得中は対象の配信が一時停止することがあります。他の Mac や外部ツールからの書き込みも止めてください。

## 保存場所と収録範囲

データ保存フォルダはローカルにも共有先にも置けます。DB 世代はその中の `db-dumps/<サイトID>/<世代ID>.sql.gz` と同名の `.json` です。ローカル root（既定 `~/Documents/LocalWeb`）は同期対象外にします。完全世代は `<ローカル root>/backups/full/<UUID>/` に `generation.lws`、`receipt.json` と管理用の `.reservation` をまとめて保存します。中身を個別に移動・編集しないでください。

完全世代には登録に必要な項目、ファイルの目録と検査値が入ります。登録フォルダ内の隠しファイルや `.htaccess`、空フォルダも対象です。リンクや特殊ファイルがあると取得を拒否します。

| サイト | ファイルと DB |
| --- | --- |
| 静的 | 登録フォルダの内容。DB なし |
| PHP（DB なし） | 登録フォルダと PHP 系列。単独の PHP ファイルを登録した場合はそのファイルだけ |
| PHP＋DB | 上記に加えて対象スキーマの論理ダンプと DB 情報 |
| WordPress | サイト内の本体、設定、テーマ、プラグイン、アップロードと DB |
| WordPress マルチサイト | ネットワーク全体のファイル、設定と DB。子サイト単位には分割できません。元と同じ localhost のポートとパスが必要です。 |

他サイト、`sites.json` 全体、共有 Apache/PHP 設定、PHP 実行環境、MariaDB データ領域、過去の DB 世代、ローカルの接続設定 `accounts.json` と `db-<サイトID>.php` は含まれません。移行先にも必要な PHP 系列と互換性のある MariaDB を用意してください。共有設定や過去の履歴も必要なら[データ保存フォルダ全体を別に保全](data-and-sync.md#バックアップと複数-mac-での共有)します。

## 世代を作成・一覧表示する

```sh
"$localweb" site-backup create --site demo
"$localweb" site-backup list
"$localweb" site-backup list --site demo
```

`vault` は保管庫の絶対パス、`archivePath` は作成した内部ファイルの絶対パスです。一覧の `generations` でサイト、日時、用途を確認します。次の `read` の後に目的の `generation` の UUID を引用符なしで貼り付け、Return を押してください。`verify`（別名 `check`）は全体を読み直して検証します。

```sh
read -r g
"$localweb" site-backup verify --generation "$g"
```

共有先に保管庫を置く場合は、次の例の `data` を実際のデータ保存フォルダに替え、空の専用フォルダか新しい名前を指定します。保管庫は所有者のみが使える権限が必要です。`--vault` の指定はその操作だけに有効です。同じ保管庫を使う操作には毎回同じ指定を付けます。`--allow-shared-vault` は同期完了を保証しません。複数の Mac で同時に操作しないでください。

```sh
data="$HOME/Web Data"
"$localweb" site-backup create --site demo --vault "$data/private-vault" --allow-shared-vault
"$localweb" site-backup list --vault "$data/private-vault" --allow-shared-vault
```

## 単一ファイルに書き出す

`--output` はファイル名を含むパスです。親フォルダを先に作成してください。相対パスは現在のディレクトリが基準です（取り込み時の `--path` は `htdocs` 基準）。拡張子は追加されません。既存ファイル、リンク、フォルダへの上書きはできません。保管庫、ローカル root、`htdocs`（サイトを含む）、共有の `db-dumps` と `config` の外を選びます。

パスの途中にシンボリックリンクがある場合も書き出せません。例外は macOS の `/tmp`、`/var`、`/etc` です。外付け SSD なら `/Volumes/` 以下の実際のマウント先、同期サービスなら実際の同期フォルダのパスを指定してください。

次は既存世代をホームに書き出し、検証する例です。`destination` は出力の絶対パス、`fileName` はファイル名です。

```sh
file="$HOME/demo.lws"
"$localweb" site-backup export --generation "$g" --output "$file"
"$localweb" site-backup verify --from "$file"
```

外付け SSD に新しく取得する場合は、マウントを確認し、`/Volumes/` 以下を実際のボリューム名とフォルダに替えます。内部世代と外部コピーの両方の空き容量を確保します。

```sh
"$localweb" site-backup create --site demo --output "/Volumes/外付け SSD/バックアップ 2026/demo.lws"
```

## ファイルから新しいサイトを作る

次はフォルダ単位で登録したサイトを同じ Mac に複製する例です。未使用の ID、`htdocs` からの相対パス、DB 名を選びます。DB なしなら `--schema` を省きます。

単一の PHP ファイルを登録したサイトでは、計画・確定の両方で `--path demo_copy.php` のように `htdocs` 直下のファイル名を指定します。WordPress マルチサイトは元と同じ localhost のポートとパスが必要なため、別のパスやポートには複製できません。

まず計画だけを表示します。`--dry-run` と `--confirm` の両方を省いたときも計画だけが表示されます。

```sh
"$localweb" site-backup import --from "$file" --site demo_copy --path demo_copy --schema lw_demo_copy --dry-run
```

`registry`、`destination`、`schema`、`url` と `conflicts` を確認します。衝突があれば指定を変えて再確認します。問題がなければ同じ指定で確定します。

```sh
"$localweb" site-backup import --from "$file" --site demo_copy --path demo_copy --schema lw_demo_copy --confirm
```

**別の Mac** には書き出したファイルだけを渡せます。初期設定後に `localweb` と `file` を設定し、`verify --from` と上記の取り込みを実行します。元の ID、パス、DB 名がすべて空いていれば三つの指定を省けます。取り込みは新規登録専用で、保管庫に世代だけを追加する機能はありません。

別の Mac の既存サイトへの完全復元は未対応です。復元時は作成 ID や登録内容、管理対象フォルダの実体と DB の所有関係を照合します。同期した同名フォルダは別の実体で、新規取り込みでも新しい作成 ID が付きます。通常の Mac 間の作業再開には[DB 世代の共有](data-and-sync.md)を使います。

## 元のサイトに戻す

対象を各 Mac で停止し、同期完了と競合の解消を確認します。元のサイトと世代を再確認してから実行してください。**現在のサイトファイルと対象 DB が置き換わります。** 共有ファイルは他の Mac にも反映され、次回の DB 保存で復元内容が発行されます。

```sh
"$localweb" site-backup restore --site demo --generation "$g" --confirm-shared-files
```

復元前にも完全世代（`purpose` が `pre-restore`）を作り、`beforeGeneration` に ID を返します。`restore --from FILE` は使えません。復元の途中経過は保管庫と世代に結び付いています。

中断したときは、元の Mac と保管庫で**再開か巻き戻しの一方だけ**を選びます。`--generation` は付けません。再開する場合は次を実行します。

```sh
"$localweb" site-backup restore --site demo --resume --confirm-shared-files
```

復元前の状態に戻す場合はこちらを使います。

```sh
"$localweb" site-backup restore --site demo --rollback --confirm-shared-files
```

## 保持と失敗時の対応

- 共有 DB ダンプの整理は既定で無効です。有効にすると既定で 7 世代、各 Mac の通常の DB 復元前退避は既定で 2 件が目安です。[保護と延期の条件](data-and-sync.md#ダンプと復元前バックアップの保持)があります。完全世代にこの設定は適用されず、自動では間引かれません。
- `site-backup` の `pin` / `unpin` は 1 世代、`freeze` / `unfreeze` はサイト ID と作成 ID が同じ世代全体を保護・解除します。完全復元ではこの系統が凍結されます。いずれも `--generation "$g"` で対象を選びます。`site-backup delete --generation "$g"` は保護されていない指定世代を確認なしで削除します。先に別のコピーを検証してください。
- 出力先の事前検査に失敗すれば取得しません。取得後の書き出しに失敗した場合は、同じ保管庫で `site-backup list` を実行し、エラーに表示された世代 ID があることを確認します。空き容量・権限・ファイル名を確認し、表示された `export` コマンドで再試行します。中断後に出力先の親に `.export-*` が残ったら、書き出しが終了し、不要な一時ファイルと確認できたものだけを削除します。
- 終了コードは成功が 0 です。取り込み計画は衝突があっても 0 なので `conflicts` も確認します。CLI が引数の解析時に検出した構文エラーやオプションの競合は 2、処理中のエラーは 1 です。`export` の `--output` や `restore` の `--confirm-shared-files` の指定漏れは処理中に検出するため 1 です。
- 通常は整形した JSON、`--json` では 1 行の JSON を標準出力に返します。`--json` の失敗時は標準エラーに `{"error":"…"}` が出ます。

## スクリプト例

毎回新しい名前で作成し、失敗した時点の終了コードを返します。アプリの場所とサイト ID は環境に合わせてください。

```sh
#!/bin/sh
localweb="/Applications/Local Web Stack.app/Contents/MacOS/localweb"
file="$HOME/demo-$(date +%Y%m%d-%H%M%S).lws"
"$localweb" site-backup create --site demo --output "$file" --json || exit $?
"$localweb" site-backup verify --from "$file" --json || exit $?
```
