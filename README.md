# MtbPro（mt-plugin-mtb-pro）

Movable Type の Data API に、**管理画面でしかできなかった操作**のエンドポイントと、
**Data API の監査ログ**を足すプラグインです（商用パッケージ）。
CLI からは mtb（OSS）の拡張 [`mtb-plugin-pro`](https://github.com/ideamans/mtb-plugin-pro) で使います。

| 機能 | エンドポイント | 許す人 |
| --- | --- | --- |
| 記事の作成者を変える | `PUT /sites/:site_id/entries/:entry_id/author` | edit_all_posts（新しい作成者に create_post） |
| ウェブページの作成者を変える | `PUT /sites/:site_id/pages/:page_id/author` | edit_all_pages（新しい作成者に create_new_page） |
| テーマにファイルを置く | `POST /themes/:theme_id/files/upload` | システム管理者＋ファイルの書き込みのスイッチ |
| テーマ書き出しの設定 | `GET` / `PUT /sites/:site_id/themeExportSettings` | テーマの書き出し |
| カスタムブロック | `GET` / `POST /sites/:site_id/blockEditor/blocks`、`GET` / `PUT` / `DELETE …/blocks/:block_id` | edit_be_blocks（テンプレートの編集） |
| Webサービスパスワードの発行（**既定で無効**。環境変数 `MTBPRO_ENABLE_API_PASSWORD_ISSUE=1` のときだけ） | `POST /users/:user_id/apiPassword/issue` | 本人（`me`）か edit_other_profile（システム管理者・無効のユーザーの分はシステム管理者だけ） |
| サイトの Data API の許可 | `GET` / `PUT /sites/:site_id/dataApi` | システム管理者 |
| アセットの差し替え | `POST /sites/:site_id/assets/:asset_id/replace` | edit_assets |
| サイトにファイルを置く・消す | `POST /sites/:site_id/files/upload`、`DELETE /sites/:site_id/files?path=` | システム管理者＋ファイルの書き込みのスイッチ |
| 監査ログを読む | `GET /auditLogs`、`GET /auditLogs/:audit_log_id` | システム管理者 |
| 利用者の管理の診断（Enterprise.pack・LDAP の設定の落とし穴） | `GET /directory`（`test=1` で LDAP を実際に引く） | システム管理者 |
| LDAP と同期し、変わったものを返す | `POST /directory/synchronize` | システム管理者・**Movable Type Advanced** |
| 利用者を行で書き出す（UTF-8） | `GET /users/bulk`（`output=csv` で CSV） | システム管理者 |
| 利用者を一括で登録・更新・削除（行ごとの結果） | `POST /users/bulk`（`users` の JSON か `file` の CSV、`validateOnly`） | システム管理者・**Movable Type Advanced** |
| いま何が使えるか（カタログ。版・開け閉め・スイッチ・権限・Enterprise.pack をまとめた `usable` と理由の `blockedBy`） | `GET /endpointPolicy` | サインインしている人 |
| **移行**: ID・作成日・更新日・作成者を保ったまま書き込む（比べてから書く。消さない） | `POST /objects/sync` | システム管理者＋移行のスイッチ |
| **移行**: アセットのファイルを所定の場所に置く（アセットは保存しない） | `POST /sites/:site_id/assets/:asset_id/restoreFile` | システム管理者＋移行のスイッチ＋ファイルの書き込みのスイッチ |

**Movable Type Advanced の4本**は Enterprise.pack の処理（`MT::Auth->synchronize_author` / `synchronize_group`、
`MT::Enterprise::BulkCreation`）をそのまま呼び、本体のエンドポイントの扱いにくいところを埋める
（書き出しが Shift_JIS・取り込みの列の数・同期が失敗しても success）。Enterprise.pack が無い MT では 409
（`/directory` と `GET /users/bulk` はどの MT でも動く）。

## Data API の監査ログ

**誰が・いつ・どのエンドポイントを・何を送って・結果どうなったか**を、専用のテーブル
（`mt_mtbpro_audit`）に残します。MT のシステムログは Data API から全消しでき、
読み取りも失敗も、どのエンドポイントかも残らないので、監査には使えません。

| 残すもの | 中身 |
| --- | --- |
| 日時 | UTC（`createdAt` は `…Z`）。絞り込みの `since` / `until` は時差が無ければ `DefaultTimezone` で読み、日付だけの `until` はその日の終わりまで。一覧の `range` に使った範囲（UTC）が出る |
| 呼んだ人・IP・User-Agent | サインイン前の失敗（パスワード違い）も残る。User-Agent は 255 文字で切る |
| エンドポイント ID・メソッド・パス（クエリつき）・サイト | 本体・MtbPro・他のプラグインの全エンドポイント |
| 送ったパラメータ | **秘密（password・token・session・authorization など）は `[redacted]`**。JSON の値の中のキー（`user={"password":…}`・一括の行）とクエリ文字列も伏せる。長い値は先頭だけ残し、元の長さと SHA-256 を添える |
| 送ったファイル | 名前・大きさ・SHA-256（中身は残さない） |
| 結果 | HTTP ステータス・エラー文・結果のリソース（`entry:42`）・かかった時間 |
| 作業の説明 | mtb の `--audit-note` / `MTB_AUDIT_NOTE`（`X-MTB-Audit-Note` ヘッダ） |

- **実行の前に1行書き、後で結果を書き足す。** 途中で落ちた操作は `status: 0` のまま残る
- **消すエンドポイントは無い。** 消えるのは保持期間を過ぎたものだけ（定期タスク `MtbProAuditPurge`。
  MT の定期タスクが動いている必要がある）
- 書き込み（POST・PUT・DELETE）は既定で全部。読み取りは `MtbProAuditReads 1` で。
  ただし**利用者の書き出し（`GET /users/bulk`）と利用者の管理の診断（`GET /directory`）は読み取りでも常に残す**（0.8.1〜）
- 監査ログの閲覧そのものも残る（一覧では既定で除く。ページがずれるため。`includeAuditReads=true` で出る）
- **残らないもの**: MT がハンドラに入る前に断るリクエスト（存在しないエンドポイント、サインインが
  要るのにトークンが無い、サイトの Data API が無効）。これは Web サーバのアクセスログで補う
- **送り手が決められる値で書き込みを失敗させられない**（0.8.1〜）。User-Agent・作業の説明・パラメータは、不正な UTF-8 と
  4バイトの文字（絵文字など。MySQL の utf8mb3 に入らない）を U+FFFD に替え、列の長さで切ってから入れる
  （パラメータの4バイトの文字は、DB の接続が utf8mb4 なら残す）。それでも書けなければ、最小限の行（エンドポイント・
  呼んだ人・時刻・`note` に `audit write failed: <理由>`）で入れ直す
- 最小限の行も書けないときは、**危ない段（`files`・`access`・`migration`）の MtbPro のエンドポイントを 500 で断る**
  （`MtbProAuditRequiredGroups`。跡を残さずにファイルを書く・利用者を変える・移行の書き込みをする、をさせない）。
  ほかの段と MT 本体のエンドポイントは止めない（止めると MT が使えなくなる）。どちらも書けなかったことはシステムログに警告で残す
- **MT のバックアップ（ツール > バックアップ）には監査ログを入れない**（0.8.1〜。サイトの復元に要らず、操作の記録と IP を
  バックアップを読める人に渡すことになるため）。監査ログを保全するなら DB の `mt_mtbpro_audit` を直接書き出す

```bash
mtb audit-logs list --since 2026-10-01 --failed true
mtb audit-logs list --user-name writer --endpoint update_entry --all
mtb audit-logs list --note 移行
```

## 許可する範囲（安全側が既定）

MtbPro には危険な操作が含まれるので、**入れただけでは何も使えません**（0.6 から。監査ログと許可状態の読み取りだけは常に開いている）。
使う機能を、次の3つのどれかで開けます。

| 方法 | どこで | 向いている使い方 |
| --- | --- | --- |
| `MtbProAllowAll 1` | mt-config.cgi か環境変数 `MT_CONFIG_MTBPROALLOWALL=1` | **AI でのテストなど、フル機能で起動したいとき**。全エンドポイント・2つのスイッチ・ユーザーの絞りをすべて開く。管理画面の設定より優先する |
| 個別のスイッチ | mt-config.cgi の `MtbProAllowFileUpload` / `MtbProAllowObjectSync` | インフラ側で特定の機能を固定したいとき（下の「スイッチ」） |
| 管理画面 | システム > プラグイン > MtbPro > 設定 | 使う機能だけ ON にする（通常の運用） |

## エンドポイントの許可（プラグインの設定）

**システム > プラグイン > MtbPro > 設定**で、上のエンドポイントのうちどれを許可するかを選択できます。

- 既定は「チェックしたエンドポイントのみ許可する（運用時）」で、**何もチェックしていない**（何も使えない）。「推奨設定を選択」で読み取りとコンテンツの編集が選ばれる。構築のあいだだけ「すべて許可する（構築時）」にする使い方もできる
- 危険度の順に5段階で表示される: 読み取り／コンテンツの編集／サーバー上のファイル／アクセス権とユーザー／移行。
  「推奨設定を選択」で、読み取りとコンテンツの編集だけが選択される
- 禁止したエンドポイントを呼び出すと **403**（`This endpoint (…) is turned off in the MtbPro plugin settings`）。呼び出しは監査ログに記録される
- **Data API から許可・禁止を変更する手段は無い**。API の認証情報を持つエージェントが自分で許可できないように、意図的に用意していない
- 監査ログを取得する2本と `GET /endpointPolicy` は禁止できない
- `GET /endpointPolicy` は**いま何が使えるかのカタログ**（0.7 から）。`version`（入っている MtbPro の版）と、
  エンドポイントごとに `usable`（設定・名簿・システム管理者か・スイッチ・Enterprise.pack・LDAP をすべて合わせて呼べるか）、
  `blockedBy`（断られる理由をすべて: `setting` `user` `superuser` `switch:file_upload` `switch:object_sync` `enterprise` `ldap`）、
  `requires`（前提）を返す。サイトごとの権限（`sitePermission`）は呼ぶときに見るので、ここでは判断しない
- 設定画面の「初期化」は設定を削除するため、**既定（何も許可しない）に戻る**
- 許可は「チェックしたもの」として保存するため、**運用時の設定にした後でバージョンアップにより追加されたエンドポイントは禁止のまま**
- 制限できるのは MtbPro のエンドポイントのみ。本体の `pre_run_data_api` は実行を中断できないため、MT 本体のエンドポイントはこのプラグインでは禁止できない。
  MT 本体の Data API は MT のロールで制限する

## 使えるユーザー（構築者だけに使わせる）

設定画面の「使えるユーザー」で「全員に許可する」を外し、使ってよい人のサインイン名を1行に1人書くと、
**その人たちだけが** MtbPro のエンドポイントを使えます（システム管理者でも、名簿に無ければ 403
`MtbPro is limited to the users listed …`）。既定は「全員に許可する」。

- 照合は**ユーザーの ID** で行う。名前は保存のときに ID に直す（名前を付け替えて、名簿の人になりすませない）。
  見つからない名前は画面に「見つかりません」と出て、その行では誰も許可されない
- 監査ログと `GET /endpointPolicy` は絞らない（監督する人を締め出さない）。`endpointPolicy` は名簿そのものは出さず、
  絞っているか（`usersRestricted`）と、呼んだ人が使えるか（`youAreAllowed`）だけを返す
- `MtbProAllowAll` があれば絞らない

## スイッチ（ファイルの書き込み・移行の書き込み）

危ない機能の ON/OFF は**2段**で決めます。**インフラの強制が優先**します。

| 段 | どこで | 効き方 |
| --- | --- | --- |
| インフラ（サーバの管理者） | `mt-config.cgi` の `MtbProAllowFileUpload` / `MtbProAllowObjectSync`、または環境変数 `MT_CONFIG_MTBPROALLOWFILEUPLOAD` など | 書いてあればその値で固定。管理画面では変えられない（「mt-config.cgi で固定」と出る）。`MtbProAllowAll 1` ならどちらも開く |
| システム管理者 | システム > プラグイン > MtbPro > 設定 の「スイッチ」 | インフラが書いていないときだけ効く。既定は OFF |

- どちらも Data API からは変えられない（エージェントが自分で開けられないように）。今の状態は `GET /endpointPolicy` の
  `switches`（`forcedBy: config` ならインフラの強制）で読める
- MT クラウドのように mt-config.cgi を触れない環境でも、システム管理者が管理画面で開け閉めできる
- **強制は上書きであって消去ではない。** 強制されているあいだに設定画面で保存しても、システム管理者の値は残る。
  強制が外れたら、システム管理者が決めていた値に戻る
- 0.4 までは mt-config.cgi だけだった。**0.5 で `MtbProAllowFileUpload 0` のように書いてあった環境はそのまま固定される**

## 設定（mt-config.cgi）

| 設定 | 既定 | 意味 |
| --- | --- | --- |
| `MtbProAllowFileUpload` | （無し） | ファイルの書き込みのスイッチを**インフラ側で固定**する（`1` で ON・`0` で OFF）。書かなければ管理画面で決める（下の「スイッチ」） |
| `MtbProFileExtensions` | `js,mjs,css,map,html,htm,json,xml,txt,csv,svg,ico,png,jpg,jpeg,gif,webp,avif,woff,woff2,ttf,otf,eot,pdf,webmanifest` | サイトのファイルとして置ける拡張子 |
| `MtbProAllowAll` | （無し） | `1` で MtbPro のすべてを許可する（主に AI でのテスト用。管理画面の設定・個別のスイッチ・ユーザーの絞りより優先） |
| `MtbProAllowObjectSync` | （無し） | 移行のスイッチ（`objects/sync`・`restoreFile`）をインフラ側で固定する。書かなければ管理画面で決める |
| `MtbProAuditLog` | `1` | Data API の監査ログを取る（`0` で止める） |
| `MtbProAuditReads` | `0` | 読み取り（GET）も残す。件数が桁違いに増える |
| `MtbProAuditValueLimit` | `2000` | 1つの値を残す長さの上限（文字数） |
| `MtbProAuditRetentionDays` | `365` | 監査ログを残す日数（`0` で消さない） |
| `MtbProAuditRequiredGroups` | `files,access,migration` | 監査ログが書けないときに 500 で断る段（カンマ区切り。`none` で断らない） |

**ファイルを書く系は4重に守っています。** システム管理者だけ／設定で明示的に有効化したときだけ／
書き込み先はテーマのディレクトリかサイトの公開パスの中だけ（`..` や `.` で始まる名前は不可）／
実行できる種類（.php .cgi .pl .sh .htaccess など）は設定に関係なく常に拒否。
**拡張子は最後だけでなく途中も見る**（0.8.1〜。`x.php.txt` も断る。Apache の AddHandler は途中の拡張子にも効く）。
サーバの設定になるもの（`.` で始まる名前・`web.config`・`*.ini`）も断る。`ini`・`config` は最後の拡張子のときだけ
（`vite.config.js` は通す）。

## 各機能の要点

- **移行（objects/sync）**: 別の MT（旧版のバックアップなど）で編集された記事・カテゴリ・アセット・テンプレート・
  アーカイブマッピング・フィールド定義を、**同じ ID・作成日・更新日・作成者のまま**書き込む。ID ごと写した本番に
  写した後の差分を足す移行のため（管理画面の復元は ID を振り直し、Data API は ID も日時も指定できない）。
  1件ずつ比べ、同じなら書かず、違う列だけを書く。`since`（写した時点）より後にこの MT で変わったものは既定で残し
  （`prefer=source` か `force` で上書き）、後から作られた別物と ID が重なったもの（`idCollision`）は書かない。
  書いたときの更新日時を覚えておく（`mt_plugindata` の `objsync:<種類>:<ID>`）ので、流し直しても自分の書き込みを「この MT での変更」と取り違えない。
  カスタムフィールドは送らなければ空にする（バックアップは空の値を書き出さない）。
  `commit` を付けないと下見だけ。**本体の保存の経路を通らない**（再構築・リビジョン・コールバックが走らない。
  書き終えたら再構築する）。移行が終わったら移行のスイッチを OFF にし、設定で `migration` の段を閉じる

- **作成者**: `authorId` か `authorName`（サインイン名）のどちらか一方。保存と再構築は本体の
  記事更新と同じ経路（コールバック・リビジョン・公開中なら再構築）。同じ作成者なら何もしない
- **テーマのファイル**: `ThemesDirectory/<theme_id>/<path>/` に1ファイル書く。`theme.yaml` を
  置けばテーマとして見える。同じ ID のテーマがあればそこへ、無ければ書き込める最初の
  `ThemesDirectory` へ。`overwrite` の既定は真
- **テーマ書き出しの設定**: `staticDirectories`（フォルダ名の配列）か `settings`（MT の保存形式）。
  **テーマを適用すると MT がこの設定を消す**ので、書き出す前に入れる
- **カスタムブロック**: 本文は MTBlockEditor 自身のブロック書き出しと同じ形（`block=` に JSON）。
  サイト 0 は全体共通。`update` は書いた項目だけを変え、知らない項目名は 400
- **Webサービスパスワード**: **既定で無効**。MT のプロセスに環境変数 `MTBPRO_ENABLE_API_PASSWORD_ISSUE=1` を
  渡したときだけ動く（管理画面の設定・mt-config.cgi・`MtbProAllowAll` では開かない。無効なら 403）。
  開けたときも、システム管理者でない人はシステム管理者と無効のユーザーの分を発行できない（ユーザーの管理の権限で
  システム管理者のパスワードを発行し、なりすますのを防ぐ）。発行した値は応答で1度だけ返る。前の値は使えなくなる
- **テーマ書き出しの `settings`**: パラメータ名はエクスポーターが持つものだけ、値は文字列か文字列の配列だけ、
  `*_ids` は数字だけ（違えば 400）。本体の書き出しが値を `load()` の条件にそのまま使うため
- **移行の入力**: `id`・`categories[].id`・`assets[].id` は正の整数、`values` の値と `tags` は文字列（か null）だけ。
  オブジェクトや配列が混ざった件は `error`
- **Data API の許可**: サイト設定 → Webサービスと同じ保存処理。`DataAPIDisableSite` が
  mt-config.cgi で固定されていれば 409
- **アセットの差し替え**: ID・URL・ファイル名を保ったまま中身を入れ替える。拡張子が変わるものは 400。
  サムネイルのキャッシュを消し、画像の寸法を取り直す。**MT のアップロード時の画像処理はかけない**
- **サイトのファイル**: アセットにせずに公開パスへ書く（.js .html はアセットにできないため）。アセットのファイルとディレクトリは断る

## インストール

`plugins/MtbPro` を MT の `PluginPath` のどれかに置き、**アップグレードを実行してから**
MT を再起動します（監査ログのテーブルを作るため。管理画面に入ればアップグレード画面が出ます。
コマンドなら `tools/upgrade --name <システム管理者>`）。

```bash
make deploy HOST=ec2-user@example.com ADMIN=admin   # 置き場所は /data/file/plugins（AWS の AMI）。ADMIN でアップグレードも流す
make deploy HOST=... PLUGIN_DIR=/var/www/mt/plugins MT_HOME=/var/www/mt RESTART="sudo systemctl restart mt"
```

`make deploy` は、サーバ上の一時ディレクトリに置いて `config.yaml` と全 `.pm` を確かめてから
差し替え、再起動します。入ったかは `mtb extensions check mtb-pro` で分かります。

## テスト

MT 本体のテスト基盤（`MT::Test::Env` / `MT::Test::DataAPI`）の上に、`plugins/MtbPro/t/` に置いてあります。
本体の CI と同じテスト用イメージ（`movabletype/test`）の中で `prove` を流します。

```bash
make test                                      # 全部（初回は MT 本体と MTBlockEditor を .cache/ に取ってくる）
make test TESTS=plugins/MtbPro/t/10_author.t   # 1本だけ
make test MT_REF=mt9.3.0 BE_REF=v1.4.0         # 別の版の MT で
```

Docker が要ります（Apple Silicon ではエミュレーションで動くので、1回 2〜3 分かかります）。

| テスト | 見ていること |
| --- | --- |
| `00_compile.t` | 全モジュールの読み込み、25 本の登録と OpenAPI 定義 |
| `10_author.t` | 作成者の変更（名前・ID、権限の両側、無効なユーザー、ページ） |
| `20_theme.t` | テーマのファイル（有効化・権限・上書き・`..`・実行形式）と書き出し設定 |
| `30_block_editor.t` | カスタムブロックの作成・部分更新・綴り違い・identifier とラベルの検証・重複・削除 |
| `40_access.t` | Webサービスパスワードの発行（既定で無効・環境変数で開ける・本人・他人・再発行・システム管理者と無効のユーザーの分は断る）とサイトの Data API の許可 |
| `50_file.t` | アセットの差し替え（ID・寸法・拡張子）とサイトのファイル（許可リスト・削除・アセットのファイルとディレクトリを断る） |
| `90_object_sync.t` | 移行の書き込み（有効化・権限・下見・ID と日時を保った作成・同じなら書かない・違う列だけ・本番の変更と ID 衝突を守る・force・無い参照・ファイルを置く） |
| `60_audit.t` | 監査ログ（記録・伏せ字・切り詰め・ファイル・作業の説明・UTC・日付の解釈・読む口・保持期間） |
| `61_audit_failure.t` | 監査ログを書き込みで落とさせない（4バイトの文字・不正な UTF-8・長さ・最小限の行・書けないときに危ない段を断る・必ず残す読み取り・バックアップから外す） |

## 動作確認した環境

- Movable Type 9.0.9（AWS Marketplace の AMI、Perl / Starman、MTBlockEditor 1.3.3）
- テスト: MT 9.0.9（movabletype/movabletype の `mt9.0.9`）、MTBlockEditor `v1.3.3`、`movabletype/test:fedora43`

## 実装の注意（MT 本体の罠）

- **`MT::Object::clear_cache` が効かない。** `cache_property` は `MT->request->cache('object_cache')` に
  書くが、`clear_cache` は `MT->request('object_cache')`（stash）を消しに行く。作成者を変えても
  応答と書き出すページに前の作成者が出る。置き場所を直接消している
- **MTBlockEditor の `new_from_json` は第2引数を省けない。** 省くと `component()` が正規表現の
  マッチ結果 `1` を返し、`1->translate` で 500 になる。コンポーネントを明示して渡している
- **`param('file')` はファイル名として振る舞うオブジェクト。** 応答に入れると JSON にできずに 500
- **新しいサイトは Data API が無効で始まる**（インストーラの最初のサイトも、API で作ったサイトも）。
  システム管理者は素通りするので気づかない
- **MTBlockEditor の検証は理由を言わない。** ラベルが空、identifier にハイフン、アイコンが大きすぎる、の
  どれも `Invalid value`。ラベルが無いと `new_from_json` の中で落ちる。同じ条件を先に見て理由を返している
- **テーマの適用は書き出し設定を消す**（Data API の apply が `theme_export_settings(undef)`）
- **列に `error` `result` という名前を付けられない。** `error` は MT::ErrorHandler、`result` は
  Data::ObjectDriver のメソッドと重なり、書いたつもりで書けない／呼ぶと検索の中で落ちる
- **列の読み出しは、値が空だとリストのコンテキストで空リストを返す。** ハッシュに並べると要素がずれる
- **`audit => 1` の `created_on` は行によって時差が違う。** サイトに属する行はサイトの時差、属さない行は
  サーバの時刻で入る。監査ログは UTC で自分で入れている
- **Data API のコールバック `pre_run_data_api.<ID>` は、ID を付けない名前で全 ID を捕まえられる**

## ライセンス

商用ライセンス（条件は別途）。mtb 本体は OSS です。
