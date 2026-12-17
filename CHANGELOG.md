# 変更履歴

## 1.3.0 (2026-12-17)

1.2.0 からの変更点 / Changes since 1.2.0

- サイト詳細の「このサイトのバックアップ…」で完全バックアップを作成し、元の Mac で同じサイトを復元できます。「サイトを複製…」でテスト用のコピーも作れます。 / Use **Site Backups…** in site details to make a full backup and restore the same site on the original Mac. Use **Duplicate Site…** for a test copy.
- サイト削除前に、アプリは既定で完全バックアップを作成・検証し、保護して残します。CLI では `site delete --full-backup` を使います。DB の削除直前に変更を検出すると停止し、唯一のコピーである保留ダンプは失われません。 / By default, the app creates, verifies and pins a full backup before deleting a site. In the CLI, use `site delete --full-backup`. Deletion stops if the final database check detects changes and preserves any pending dump that is the only copy.
- 登録が 0 件でも「バックアップと復元…」から保管庫の世代を別のサイトとして復元したり、別の Mac から `.lws` を取り込んだりできます。完全バックアップは暗号化されません。[バックアップガイド](docs/ja/backup.md) / Open **Back Up and Restore…** to restore a vault generation as another site or import a `.lws` file from another Mac, even with an empty site list. Full backups are unencrypted. See the [backup guide](docs/en/backup.md).
- 元のサイトへの復元が中断した場合は「完全復元の復旧」で再開または巻き戻しができます。復旧まで再公開を防ぎ、ローカル環境の切り替えを延期します。 / **Full Restore Recovery** offers resume or rollback when available. Until recovery finishes, the app prevents the affected site from going live again and defers local environment switches.
- バックアップや完全復元の途中でサイトのフォルダや登録内容が変わると、そのサイトは停止したままになり、保存済みのバックアップは残ります。フォルダと同期状況を確認してから起動してください。Apache の設定を適用できない場合は確認できたサイトだけで再試行し、再び失敗すると Apache を停止します。 / If a site folder or registration changes during backup or full restore, the site stays stopped and saved backups remain available. Check the folder and sync before starting it again. Apache retries with verified sites only and stops if that fails.
- 同じサイト ID で作り直したサイトは、DB がなくても手動で起動してください。ソケットのパスが長すぎる場合は、パスの短いローカル環境フォルダを選ぶよう案内します。 / Start a recreated site explicitly, even if it has no database. If the socket path is too long, the app prompts you to choose a shorter local environment path.
- DB の切り替え前に完全復元が失敗しても、現在の DB は残ります。アプリと CLI は復旧の完了に必要な世代の全ファイルを検証し、失敗すると復旧記録を残します。凍結の代表世代が見つからなくても、同じ系統の保護は続きます。 / A failed full restore keeps the current database if the switch has not started. The app and CLI fully verify the generation needed to finish recovery and keep the recovery record if verification fails. Frozen generations stay protected even if the generation representing the group is missing.
- 完全復元の中断中でも、完全バックアップ用の一時 DB を確認して停止できれば、終了時にほかのサイトを保存できます。同名サイトの処理を再開するときは、旧 DB のアカウントに変更がないか確認します。 / On quit, the app can save other sites during interrupted recovery if it can verify and stop the temporary backup database. When you resume conflict resolution for a recreated site, the app checks for changes to the earlier database account.
- 別の Mac で同じ ID のサイトを作り直すと、旧 DB を保護するため起動を止めます。旧 DB を退避するか、条件を満たせば削除できます。中断した削除や競合解決は同じバージョンで完了してください。 / If another Mac recreates a site with the same ID, startup stops to protect the earlier local database. Archive it or delete it when eligible. Finish interrupted deletions and conflict resolution with the same version.
- 「退避データ（このMac）」で退避した DB やサイト削除時の SQL を確認し、SQL の書き出しや退避データの削除ができます。 / **Archived data (this Mac)** lets you inspect local archives and SQL saved at site deletion, export SQL and delete archives.

## 1.2.0 (2026-12-13)

1.0.0 からの変更点 / Changes since 1.0.0

- 同梱 CLI の `site-backup` で、サイトのファイル、登録情報、使用している DB をまとめて保存できます。`create --output FILE` は保管庫に世代を残し、ファイルにも書き出します。ファイルは別の Mac でも新規サイトとして取り込めます。既存サイトの復元には元の Mac で保管庫の世代を使います。[バックアップガイド](docs/ja/backup.md)を参照してください。 / The bundled `site-backup` command saves site files, registration details and the site database, if any. Use `create --output FILE` to keep a vault generation and export a file. Import the file as a new site on this Mac or another Mac. Restore an existing site from a vault generation on the original Mac. See the [backup guide](docs/en/backup.md).
- 静的サイトと DB なしで登録した PHP サイトの起動時に MariaDB を起動しないようにしました。 / Static sites and PHP sites registered without a database no longer start MariaDB.
- Apache、MariaDB、PHP-FPM の各系列の状態を起動・停止の途中から個別に表示します。処理中はタイルに進捗インジケータが表示されます。タイルを選ぶとバージョン、エラー、ログを確認できます。 / The dashboard updates Apache, MariaDB and each PHP-FPM series individually during startup and shutdown. A spinner marks work in progress. Select a tile for version details, errors and logs.
- サイトの選択、作成、取り込みに合わせて起動方法が「サイト」に切り替わり、起動ボタンにサイト名が表示されます。サイト一覧と詳細に画面の約半分を確保し、操作結果の全文を「詳細」で読めるようにしました。 / Selecting, creating or importing a site switches Startup Mode to Site and names the site on the start button. The list and site details occupy about half the dashboard. Open Details to read the full operation result.
- 「Apache のみ」「Apache＋PHP」では、ドキュメントルートとアクセスURLを表示します。停止中でも Finder でフォルダを開けます。配信中はブラウザでも開けます。起動ボタンは「起動」と表示します。 / Apache Only and Apache + PHP show the document root and access URL. Open the folder in Finder at any time or open the URL in a browser while it is served. The start button is labeled “Start”.
- 「起動と停止」とサイト詳細の停止ボタンは、保存対象の DB があれば「停止してDBを保存」、なければ「停止」と表示します。一括停止では、停止済みサイトの未保存・保留・保存失敗の DB も対象です。 / The stop button under Start and Stop and in site details reads “Stop and Save Database” when there is a database to save and “Stop” otherwise. Stopping all sites includes stopped sites with unsaved changes, a pending save, or a previous save failure.
- 「起動と停止」の隣に「DB 管理」を追加しました。MariaDB と phpMyAdmin を個別に操作でき、確認時刻、使用元、操作できない理由を確認できます。GUI と CLI のどちらで起動しても、もう一方から停止できます。 / DB Administration beside Start and Stop offers separate controls for MariaDB and phpMyAdmin. It shows the last check time, active users and reasons for unavailable actions. Start either service in the app or CLI and stop it from the other.
- 「設定」の「DB 管理」で管理ユーザー `_lws_db_admin` のパスワードと PHP 系列を設定できます。管理対象は登録サイトの DB に限られます。設定記録と稼働中の DB での確認結果を区別し、phpMyAdmin には localhost のポート 40000–40799 を自動選択します。 / Set the password for `_lws_db_admin` and select PHP in DB Administration settings. The account is limited to registered site databases. The app distinguishes saved setup records from live account verification and selects a localhost port from 40000–40799 for phpMyAdmin.
- CLI に `db-admin status|info|set-password|php|open|stop|db-status|db-start|db-stop` を追加しました。 / Added `db-admin status|info|set-password|php|open|stop|db-status|db-start|db-stop` to the CLI.
- phpMyAdmin の設定が書き換わり、MariaDB の利用状況を確認できない場合は、DB の復元と停止を保留します。 / Database restores and shutdown are blocked when changes to the phpMyAdmin configuration prevent verification of MariaDB usage.
- 共有登録の同期競合時に他の変更を保持し、所有者や形式を確認できないバックアップや管理用 Web サービスの記録を保護します。再起動やボリュームの再マウント後も同じサイトフォルダの所有を確認できます。 / Concurrent changes to shared registrations are preserved. Backups and administration web records with uncertain ownership or format are protected. Site folder ownership checks now survive restarts and volume remounts.
- WordPress サイトの削除時に、利用者が指定した既存フォルダも、安全条件を満たせばゴミ箱に移せます。初期値はオフで、オンにすると対象の絶対パスを表示します。削除を再開して移動に失敗した場合は、確認できた登録とフォルダの状態を表示し、再試行または中断記録の破棄を案内します。 / When deleting a WordPress site, you can also move a verified existing folder to the Trash. The checkbox starts unchecked and shows the absolute path when selected. If the move fails during a resumed deletion, the error reports the verified state of the registration and folder and explains how to retry or discard the interruption record.
- MariaDB の起動が遅いときは最大 60 秒、データ領域の確認を待ちます。応答待ちの時間切れや起動中の終了時は、MariaDB のログの場所を表示します。 / A slow MariaDB startup now waits up to 60 seconds for data directory verification. If MariaDB times out or exits during startup, the message shows where to find its log.
- ファイル数の多いサイトを登録していると「サービスの状態確認がタイムアウトしました」と表示され、サービスの状態が「取得失敗」になる問題を修正しました。状態確認ではサイトフォルダを走査しません。`.htaccess` は起動・公開のときに確認し、その結果を表示します。応答に時間がかかるページはバックグラウンドで確認し、結果が出るまで「ページの応答を確認中…」と表示します。 / Fixed service status timing out and showing every service as “Check failed” when registered sites contain many files. Status checks no longer scan site folders. `.htaccess` is checked when a site starts or is published, and the dashboard shows the recorded result. Slow pages are checked in the background and show “Checking page response…” until the result arrives.
- 「必要なソフトを確認…」で、開発版の Homebrew（例: `7.0.19-43-ge88a432`）が「取得できません」と表示される問題を修正しました。更新候補とはリリース番号で比較します。バージョンを読み取れない場合は「導入済み（バージョン不明）」と表示します。 / Fixed Software Check reporting Homebrew development versions (for example `7.0.19-43-ge88a432`) as unavailable. Update candidates are compared by release number. Installed copies with unrecognized version output are shown as “Installed (version unknown)”.
- 終了操作の直後に画面上部へ「終了を準備中…」または「DB の保存を準備中…」を表示し、保存開始後は対象サイトと進捗を表示します。ヘルプなどのシートを表示中でも終了操作を受け付け、シートを閉じて終了処理を進めます。 / A banner appears immediately on quit and shows progress and the target site when saving begins. Quit also works while a sheet such as Help is open. The app closes the sheet and continues quitting.

## 1.0.0

- 共有ダンプは有効化後の発行時に既定 7 世代、各 Mac の通常の復元前バックアップは世代の保存記録の確定後と復元ジャーナルの確定・削除後に既定 2 件を目安に、サイトごとに自動整理します。全 Mac の更新と同期を確認してから共有側の整理を有効にします。同期途中や分岐などで延期した場合は次の発行で再試行します。設定で保持件数、直近の結果、延期理由を確認し、手動でも整理できます。

- ダッシュボード上部の「停止」と通常終了で、公開中や停止済みの未保存・保存保留・保存失敗の DB を扱います。発行直前に共有履歴を照合し、共有に新しい世代があれば古い DB からの発行を止めます。共有に新しい世代があり、ローカル DB に変更がある場合や比較できない場合は `backups/unpublished/<ID>/` に退避し、共有に保存していないこと、理由、退避先を保存結果に表示します。退避は件数による整理の対象外で、終了時に退避に失敗した場合は再試行や保存せずに終了を選べます。
- 確認できる保存済み世代と DB の内容が一致する場合、アプリと CLI は新しい世代を作りません。WordPress 本体・プラグイン・cron が DB を書き換えた場合は、手動の操作がなくても変更として保存します。比較用の一時ダンプは処理後に片付けます。採用した分岐を記録する保存では、DB が同じでも新しい世代を作ります。同じ内容の未共有退避は再利用します。
- 条件を満たすと通常の「起動」でローカル DB を退避し、共有の最新版で起動します。世代と退避先を表示し、退避や試験復元に失敗した場合は元の DB を保持します。
- 選択可能な分岐があるサイトをマウスや矢印キーで選ぶか「起動」を押すと、サイト名と ID が入った DB 世代選択が開きます。閉じた後は詳細の「採用する DB 世代を選ぶ…」か「起動」で開き直せます。採用すると、一覧の状態が変わり、詳細に世代と、採用したセッション中は退避先が表示されます。次の保存で採用が記録されます。「起動」から選んだ場合は、現在の履歴と状態を再確認してから起動します。
- 共有フォルダに 30 分を超えて残った発行用一時ファイルは同期状態に表示し、整理だけを止めます。共有フォルダがファイルロックに対応していない場合も、直前の履歴照合を行って保存を続けます。

- サイト削除が中断し、共有のサイト登録が同期で戻った場合は、フォルダやデータベースを削除せずに停止します。サイトを残す場合は、アプリや CLI から中断記録だけを破棄できます。
- MAMP から WordPress を取り込むときに、移行元の DB 設定と、URL 置換に使う WordPress の実際の接続先を確認します。照合できない場合やコンテンツディレクトリがサイト外を指す場合は、取り込みを中止します。

- MAMP から取り込むときの MySQL の固定版判定を外しました。MAMP の設定と同梱サーバーの系列を照合して取り込みを試みます。失敗すると、検出したサーバー版、失敗した段階と理由を警告に表示し、CLI でも同じ内容を表示します。

- 日英のセットアップガイドとアプリ内ヘルプに、1.0.0 が使う Apache・PHP・MariaDB の系列と更新範囲を記載しました。MAMP の同梱 MySQL を使うことと、macOS 版 MAMP 7.6 で取り込みを試したことと、取り込みの可否が MySQL の構成やサイトによって異なることを日英の文書とヘルプに記載しました。

## 0.9.2

- アプリメニューに「設定…」（⌘,）を追加しました。ダッシュボードの「設定」ボタンと同じ画面を開きます。
- 設定からローカル環境フォルダを選べるようにしました。次回起動時にサービスの停止と予約先のフォルダを確認して切り替えます。DB や設定は元のフォルダに残ります。切り替え操作のエラーは設定の該当箇所に表示します。日英のアプリ内ヘルプを操作手順中心に整理し、公開ガイドにフォルダの選び方を追記しました。
- 日英 README に開発の経緯を加え、静的サイト・PHP サイト、CMS の手動導入、WordPress の作成・削除を個別のガイドにまとめました。
- 新規セットアップでは Homebrew の標準 `php` の導入を案内します。サイトに合った系列の選び方、WP-CLI のメモリ設定、確認済みの動作を日英ガイドとアプリ内ヘルプに記載しました。Joomla と WordPress の検証条件、CLI で PHP 系列を切り替える手順を明記しました。
- README の「入手方法」にソースからのビルド案内をまとめ、導入ガイドとアプリ内ヘルプの初回起動手順を揃え、アプリの入れ替え手順を更新しました。
- 日英クイックスタートを追加し、README、導入ガイド、アプリ内ヘルプの入手案内を更新しました。README に開発で活用した AI ツールを記載し、文章を整理しました。`LOCALWEB_HOME` を指定した起動例を `open -n` に更新しました。
- MIT ライセンスを採用し、公開用の書き出しに `LICENSE` を含めます。
- 日英の開発ガイドに、Python 3.9 以降が必要であることと、確認済みの macOS 付属 Python の版（3.9.6）を記載しました。
- MAMP の取り込み経路ごとの確認範囲と、所有が一致しないローカル DB の退避手順を案内します。
- 公開用の書き出しに日本語 README を加え、旧配布専用ファイルと内部の設計文書を除きます。

- 両モードで、SQL ダンプ（`.sql`、`.sql.gz`、`.sql.zip`）、PHP の代替拡張子、`.inc`、ドットファイル、`~` で終わる名前、`.php.bak` などの PHP バックアップ、`wp-config` とそのバックアップへの HTTP アクセスを拒否します。サイトモードの静的サイトでは `.php` も対象です。PHP からの `.inc` の読み込みは引き続き使えます。
- サイト用・ヘルスチェック用の待受は、`localhost` と `127.0.0.1` を受け付けます。ポートを指定する場合は各待受の設定値を使います。絶対 URI 形式の HTTP リクエストと `CONNECT` は拒否します。
- 削除処理中に同一・親・子フォルダを使う登録を検出すると、現存するフォルダ・登録・DB を保持して以降の削除を中断します。パスはボリュームの大文字小文字の扱いに従って照合します。登録削除後は、同期で元の登録が戻った場合も照合し、参照が残る DB とアカウントを保持します。
- README と日英ヘルプに、依存ソフトの動作確認版とセキュリティ修正版、PHP 8.2 のセキュリティサポート終了日（2026-12-31）、当時の MAMP 取り込みで動作確認した同梱 MySQL 8.0.46 と MySQL 8.0 の延長サポート終了、取り込んだ WordPress の更新手順を記載しました。

## 0.9.1

- macOS の「システム設定」→「一般」→「言語と地域」→「アプリケーション」で、Local Web Stack とヘルプの表示言語に日本語・英語を選べるよう、翻訳とヘルプをアプリ本体に収録します。

## 0.9.0

- 共有フォルダを利用したアプリ内アップデート機能を削除しました。
- 0.8.x 以前からは、アプリを終了して新しい ZIP を展開し、アプリを手動で入れ替えます。ローカル root とデータ保存フォルダを引き継ぎます。[ZIP でアプリを入れ替える](docs/ja/setup.md#アプリの入れ替え)
- README にソースからのビルド手順を追加し、同梱の日英ヘルプ、インストール手順、開発ガイドを 0.9.0 の操作に合わせました。

## 0.8.0

- CLI の出力言語は macOS の優先言語設定に従います。
- メニュー、ダッシュボード、パネル、通知、操作時のエラーとヘルプを日本語・英語で表示します。表示言語は macOS の優先する言語またはアプリごとの言語設定で決まります。

## 0.7.1

- サイトの作成 ID でローカル DB と共有履歴の所有を照合し、同名で再作成された別サイトのデータを誤って使うことを防ぎます。共有先を使う全 Mac を 0.7.1 以降に更新し、最後に保存した 1 台で初回移行して、作成 ID が全端末に同期されてから利用を再開してください。
- 由来を確認した旧ローカルデータを GUI または `site adopt-local` で引き継げます。不要な旧データは GUI または `site archive-local` で退避できます。
- 中断した削除と復元を一覧で確認し、削除の完了や復元の再開、登録が消えた復元記録の退避ができます。データ領域を照合できない間は関連操作を停止します。
- 削除・退避・引き継ぎ・削除再開の CLI は `--dry-run` で計画を確認し、`--yes --plan-token <UUID>` で実行します。計画表示では共有登録を変更しません。
- 旧版が起動した MariaDB でデータ領域の識別情報がない場合は再起動が必要です。公開を停止できる時点で停止し、通常のデータ領域を確認してからサイトを起動してください。
- MAMP 取り込みでは移行元とコピーの実効コンテンツディレクトリを検査し、DB ドロップインがある場合や実効位置を静的に確定できない場合は中止します。取り込み中にサイト登録が変わった場合も中断します。
- サイト登録の更新時に他の登録や未知の項目を保持し、対象の登録が変わっていれば中止します。同期フォルダでは前の Mac で保存し、両方の同期完了を確認してから次の Mac を操作してください。

## 0.7.0

- 画面とヘルプで共有ルートを「データ保存フォルダ」と呼び、1 台での利用と複数の Mac での共有の手順を整えました。CLI の引数は `init --shared-root <dir>` です。
- MAMP 取り込みで URL パスが変わる場合は、コピー側の `.htaccess` の WordPress ブロックを調整します。変更前のファイルはローカルに退避し、ブロック外の `RewriteBase` または `RewriteRule` に残った旧パスを警告します。
- アプリと CLI から、MAMP の単一 WordPress サイトを一括で取り込めます。DB の試験復元、ファイルのコピー、接続設定、URL 置換（パス境界を考慮）、トップページと公開投稿1件の確認を行います。移行元の DB 設定は文字列で定義されている場合だけ変換し、サイト直下の `wp-config.php` の旧版・退避ファイルは共有先へ置かずにローカルの移行ジョブへ退避します。MAMP のドキュメントルート、入れ子の WordPress、移行元と取り込み先が重なる指定は取り込みません。
- 削除計画に、アプリが作成したフォルダと利用者が指定したフォルダの扱いを表示します。
- MAMP 取り込みでは、サイト直下の `.wp-config` で始まる隠しファイル、`#wp-config.php#` などの設定の退避物、`wp-config*.php` または `wp-config_php` に Vim のスワップ拡張子（`.s` と英字2文字）が付いたファイル、および `.git`・`.svn`・`.hg` をローカルへ退避します。`.wp-config` で始まるディレクトリは通常どおり取り込み、入れ子の WordPress は引き続き検出します。URL 置換は Markdown リンクと CSS の `url('…')` に対応し、置換済み URL とアポストロフィで続く兄弟パスを保持します。
- 段階2の検証では DB ドロップイン（`wp-content/db.php`）のあるサイトを拒否します。管理者作成前に設定定数と WordPress の DB 接続が返す DB 名・ソケットを検証用の値と照合します。
- サイト削除時に確認済みの登録・フォルダと保留中ダンプを照合し、削除が成功するまで保留状態とダンプを元の場所に保ちます。巻き戻し時は書き戻し直前までの登録変更を再確認し、競合時は削除前の行をローカルに保存して「復元未完了」と表示します。
- アプリと CLI から、WordPress、空の PHP サイト（DB を追加可）、静的サイトを作成できます。
- DB を利用するサイトの詳細から、手動で CMS を導入する際に使う接続情報をコピーできます。
- 削除する範囲を確認してサイトを削除できます。ローカル DB は削除前にダンプを保存し、共有 DB 世代は退避します。アプリが作成したフォルダは、選択するとゴミ箱へ移せます。

## 0.6.1

- 0.6.0 からのアプリ内更新を確認するための版です。機能の変更はありません。

## 0.6.0

- 「更新して再起動」を選ぶと、終了時の保存とサービス停止を待ったままアプリが止まる不具合を修正しました。

## 0.5.2

- 共有ルートを移動して旧パスがなくなったとき、サービス停止中に設定画面または CLI から移動先を選び直せるようにしました。
- アプリ内ヘルプをオフラインの HTML に変更し、目次、仕組みの図、主要フォルダの表、トラブルシューティングを追加しました。
- アプリメニューに「Local Web Stack について」を追加し、バージョン、ビルド番号、著作者を確認できるようにしました。

## 0.5.1

- Apache と MariaDB に実際のバイナリの版を表示。PHP-FPM カードは幅に応じて折り返し、多数の系列は稼働数付きの要約から展開できます。
- 「必要なソフトを確認…」で必須・任意、導入済みの版、ローカルの Homebrew 情報から分かる更新候補を表示。「PHP を再検出」で Homebrew の PHP 系列と FPM を調べ直します。
- 「ヘルプ」をアプリに同梱。サイトモードの個別 URL、htdocs の一覧表示、共有設定、保存・復元、端末の切り替えの手順を掲載しました。
- 「DB を保存」と CLI の `save --keep-running <site>` で、サイトの公開を続けながら保存世代を作成できます。稼働中は保存後も未保存扱いを続けます。
- サイト詳細の操作ボタンを狭い幅で折り返し、ラベルを全文表示します。

## 0.5.0

- 選択済みの共有ルートから安定版とオプトインの検証版を確認。既存の EdDSA 鍵で ZIP の署名を検証し、保存・停止後に一時ヘルパーでアプリを入れ替える。
- Apple Silicon 用 ZIP のビルド、検証、署名、配布を自動化した。
- 新しい Mac のセットアップ手順を追加。

- 共有の `config/apache.conf` と `config/php.ini` を追加。起動時に検査し、新しい設定に誤りがあれば稼働中の構成を維持する。
- htdocs モードで `.htaccess` の `Options +Indexes`／`-Indexes`、`DirectoryIndex`、`IndexIgnore` に対応。PHP ソースや保護ファイルの配信制限を維持する。
- 起動方法にかかわらず登録済みサイトを一覧表示し、検出した PHP-FPM 系列ごとのサービス状態を表示する。

## 0.4.0

- アプリメニューから旧配布方式の更新を手動で確認できるようにした。
- 更新前にアプリの ZIP バックアップを作成し、終了時の保存とサービス停止を経て差し替える。検証版は隠し設定で有効にした端末だけに提示する。
- Apple Silicon 用 ZIP のローカルパッケージ化、リリース用 EdDSA 署名とメタデータ作成、公開前のオフライン検証、検証後の共有コピー手順を追加した。

## 0.3.0

- サイト登録なしで共有 `htdocs` を配信する「Apache のみ」と「Apache＋PHP」をダッシュボードと CLI に追加。公開中のサイトがある場合は「停止して保存」を案内する。停止中のサイトに未保存の DB があっても切り替えられ、htdocs の起動・停止でローカルの DB 世代状態と共有側の DB 世代は変わらない。現在のモードと PHP 系列は状態に表示する。
- htdocs モードで `.htaccess` のアクセス制限を有効にし、`Options` の変更は許可しない。PHP 系ファイル・ドットファイル・バックアップ・`wp-config` の拒否は `.htaccess` から解除できない。
- ダッシュボードのサービスカードで状態文言が切れる問題を修正し、「サービス」と「サイト」の見出しで両者の状態を区別。
- 定期的な状態確認が操作の排他を使わないようにし、「状態を確認中」の間も起動・保存を行えるよう修正。状態確認は 5 秒でタイムアウトし、前回値の表示中であることを示す。
- 共有ソースを各 Mac でビルドできるよう、生成物を同期対象外に配置。CLI に `--version` を追加。

## 0.2.0

- サブディレクトリ型 WordPress マルチサイトの登録に対応。保存済みドメインとサイト用ポートが一致しない場合は、GUI と CLI で理由を示して公開を止める。
- マルチサイト全体の URL 置換を WP-CLI で事前確認し、ネットワーク設定と投稿 GUID を照合できる移行手順を追加。

## 0.1.0

- サイト別の PHP-FPM、Apache、MariaDB を管理する日本語の macOS アプリと同梱 CLI を追加。
- サイトとサービスの状態表示、環境診断、ローカル設定、終了時の DB 保存とサービス停止に対応。
- DB の世代別ダンプ、復元、競合時の手動選択、MAMP からの単一 WordPress サイト移行に対応。
- Apple Silicon 向けの ad-hoc 署名済み ZIP を作成し、展開・署名・起動を検証するスクリプトを追加。
