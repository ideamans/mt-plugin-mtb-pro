# CLAUDE.md — mt-plugin-mtb-pro

Movable Type の Data API に「管理画面でしかできなかった操作」のエンドポイント（16本）と、**移行のための ID を保った書き込み**（2本）、
**Data API の監査ログ**（記録＋読む2本）、**Movable Type Advanced の利用者の一括処理と LDAP**（4本）、**運用時にエンドポイントを閉じる設定**（読む1本）を足す MT プラグイン（`plugins/MtbPro`）。Perl。
**商用パッケージ**（mtb 本体は OSS）。ライセンス表記を MIT に戻さないこと。

**CLI 側は別リポジトリの mtb 拡張** `../mtb-plugin-pro`。2つで1組なので、
エンドポイントを変えたら**必ず両方を直す**:

| ここを変えたら | 拡張側で直すもの |
| --- | --- |
| ルート・メソッド・パラメータ（config.yaml・各 .pm） | `spec.json`。こちらの `OpenAPI.pm` も |
| エンドポイント ID | `mtb-extension.json` の `requires.endpoints` |
| 版 | `mtb-extension.json` の `requires.mtPlugin.version` |
| 権限・エラー・挙動 | `llm.md` と `plugins/mtb-pro/skills/mtb-pro/SKILL.md` |

## 構成

| ファイル | 中身 |
| --- | --- |
| `config.yaml` | エンドポイント・コールバック・定期タスク・テーブルの登録と設定（`MtbProAllowFileUpload` `MtbProAllowObjectSync` `MtbProFileExtensions` `MtbProAudit*`） |
| `lib/MtbPro/Policy.pm` | **全エンドポイントの関所**（handler はすべて `Policy::run`、本来のハンドラは `mtbpro_handler`）・危なさの段・プラグインの設定画面・`GET /endpointPolicy` |
| `lib/MtbPro/Util.pm` | 共通部品。**ファイルを書く系の守り（4つ）はここに集めてある** |
| `lib/MtbPro/OpenAPI.pm` | 全エンドポイントの OpenAPI 定義（表1つ。`spec_<ID>` を生やす） |
| `lib/MtbPro/DataAPI/Author.pm` | 作成者 |
| `lib/MtbPro/DataAPI/Theme.pm` | テーマのファイル・書き出し設定 |
| `lib/MtbPro/DataAPI/BlockEditor.pm` | カスタムブロック |
| `lib/MtbPro/DataAPI/Access.pm` | Webサービスパスワード・サイトの Data API |
| `lib/MtbPro/DataAPI/Directory.pm` | 利用者の管理の診断・LDAP の同期（変わったものを返す）。Enterprise.pack を使う |
| `lib/MtbPro/DataAPI/UserBulk.pm` | 利用者の一括の書き出し・取り込み（行ごとの結果）。Enterprise.pack の BulkCreation を使う |
| `lib/MtbPro/DataAPI/File.pm` | アセットの差し替え・サイトのファイル |
| `lib/MtbPro/DataAPI/ObjectSync.pm` | 移行: ID と日時を保った書き込み（比べてから書く）・アセットのファイルを置く |
| `lib/MtbPro/Audit.pm` | 監査ログの記録（`pre_run_data_api` / `post_run_data_api`）・保持期間の削除・UTC の時刻 |
| `lib/MtbPro/AuditLog.pm` | 監査ログのテーブル（`mt_mtbpro_audit`） |
| `lib/MtbPro/DataAPI/AuditLog.pm` | 監査ログを読む口（消す口は作らない） |

## 守ること

- **ハンドラに `require_*`（システム管理者・スイッチ・Enterprise.pack・LDAP）を足したら、`Policy.pm` の `%REQUIRES` も直す。**
  `endpointPolicy` の `usable` / `blockedBy` はこの表から作る。`t/88_catalog.t` が「usable: false と言ったものは実際に断られる」を
  状態ごとに総当たりし、表が全エンドポイントを持つことも見る
- **エンドポイントを足したら、config.yaml では `handler: '$MtbPro::MtbPro::Policy::run'` と
  `mtbpro_handler:`（本来のハンドラ）の2行で書き、`Policy.pm` の `@GROUPS` のどれかの段に入れる。**
  入れ忘れると運用時に閉じたまま開けられない（`t/80_policy.t` が落ちる）。段は危なさで選ぶ。
  本体の `pre_run_data_api` は戻り値を見ないので、コールバックでは止められない
- **開け閉めの設定を変える口を Data API に作らない**（エージェントが自分で開けられてしまう）
- **Webサービスパスワードの発行（`issue_api_password`）は既定で無効**（2026-12 のセキュリティレビュー）。MT のプロセスの環境変数
  `MTBPRO_ENABLE_API_PASSWORD_ISSUE=1` でだけ動く（管理画面・mt-config.cgi・`MtbProAllowAll` では開かない）。`%REQUIRES` では
  `env:<名前>`。開けても、システム管理者でない人はシステム管理者と無効のユーザーの分を発行できない（ユーザーの管理の権限からの昇格を防ぐ）。
  テストでこのエンドポイントを呼ぶときは `$ENV{MTBPRO_ENABLE_API_PASSWORD_ISSUE} = '1'`
- **利用者の JSON から取った値を `load()` の条件や `column()` に渡す前に、型を見る。** ハッシュが混ざると
  Data::ObjectDriver が `{ op => ..., value => ... }` の `op` を SQL に連結する（SQL を差し込める）。ID は `\A[1-9]\d*\z`、
  値は ref でないことを確かめる（`Theme.pm` の `settings`・`ObjectSync.pm` の `_check_input`）。本体が後で読む設定に保存するものも同じ
- **既定は安全側**（0.6〜）。入れただけでは何も使えない。開けるのは `MtbProAllowAll`（インフラ・AI のテスト用）・
  個別のスイッチ（インフラ）・管理画面の3つ。テストは `MtbProTest::open_endpoints` で「すべて許可」にしてから書く
- **禁止したものはどうやっても通らないこと**がこのプラグインの値打ち。担保しているテスト: 全エンドポイントが関所
  （`Policy::run`）を通る（`80_policy.t`）・名簿に無い人は登録されている全エンドポイントで断られる（`86_users.t`。
  新しいエンドポイントも自動で対象）・名前の付け替えでなりすませない（ID で照合）・ファイルの置き場所をサイトの外にできない
  （`90_object_sync.t`）。エンドポイントを足したら、この総当たりが通ることを確かめる
- **重要な ON/OFF スイッチは2段**（2026-11-21 の方針）。インフラが mt-config.cgi か環境変数に書けばその値で固定
  （管理画面では変えられない）、書かなければシステム管理者が管理画面で決める（既定 OFF）。**インフラの強制が優先**。
  実装は `Util.pm` の `%SWITCHES`・`switch_state`・`require_switch`。スイッチを足すときもこの形にし、`config_settings` に
  **`default` を置かない**（置くと「インフラが書いた」と区別できない）。強制中の画面は disabled（送られない）なので、
  システム管理者の値を hidden で持ち回る（無いと、強制中に保存しただけで管理者の ON が消える。dev の画面で実際に起きた）
- **新しく足すのは「管理画面でできて Data API でできない」ものだけ。** 判断の基準は
  mtb と同じ「サイトを1つ作り切れるか」。復元のような重くて戻せない操作は入れない。
  **例外は移行の段（`migration`）だけ**（2026-11-21 に利用者の判断で足した。旧環境の差分を ID と日時を保ったまま
  本番へ足す移行は、管理画面でも Data API でもできないため）。この段は移行のスイッチが ON でないと動かず、
  比べてから書き、消さない。ほかの段にこの種の口を足さない
- **「サイトの中か」は `ObjectSync.pm` の `_inside`（`_resolve`）で、まだ無いディレクトリも含めて比べる。** 在る所までさかのぼった親だけを比べると、サイトのディレクトリがまだ無いときにサイトの外と断る（0.6.0〜0.8.1。移行先で初めて置くサイトで実際に起きた）。無い部分を実体のパスへつなげ直してから前方一致を `/` 区切りで見る
- **拡張子は `is_executable` で見る**（名前の途中の拡張子も見る・`.` で始まる名前も断る。0.8.1〜）。`_ext` で最後だけを見て断らない
- **ファイルを書く系は `require_file_upload` を通す**（システム管理者＋ファイルの書き込みのスイッチ）。パスは
  `safe_relative_dir` / `safe_file_name`、拡張子は `deny_executable` か `allowed_extension`。
  1つでも飛ばすと、公開された Data API からサーバにファイルを置けてしまう
- **保存は本体と同じ経路**（`save_object`、`build_post_save_sub`）。`->save` を直接呼ぶと
  コールバックもリビジョンも再構築も飛ぶ。**例外は `DataAPI/ObjectSync.pm`**（飛ばすのが目的。再構築と外部への同期を
  移行の途中で走らせないため）。更新日時を保つため `modified_by` の setter（`modified_on` も今にする）を使わず `column` で書く
- **権限は管理画面と同じ条件**。管理画面のコード（`lib/MT/CMS/*.pm`、プラグインの App/）を読んでから決める
- **`config.yaml` の値に `: ` を含めるなら引用符で囲む。** YAML として読めないと MT ごと
  起動しなくなる（説明文で実際に落ちた。`make deploy` は再起動の前に確かめる）
- **テーブル（`MtbPro::AuditLog`）の列を変えたら `schema_version` を上げる。** 上げないと
  列が作られない。上げたら利用者側でアップグレード（管理画面か `tools/upgrade`）が要る
- **列に `error` `result` を使わない**（MT のメソッドと重なる。README「実装の注意」）。他にも
  MT::Object / Data::ObjectDriver のメソッド名は避ける
- **列の値をハッシュや関数の引数に並べるときは `scalar`**（空だと空リストになってずれる）
- **監査ログの時刻は `MtbPro::Audit::utc_ts` で入れる。** `audit => 1` に任せると行ごとに時差が違う
- **監査ログを消す口を作らない。** 消せると、問題のある操作をした当人が跡を消せる
- **監査ログが書けなくても操作を止めない**（`eval` で囲み、システムログに警告）。**例外は危ない段**（0.8.1〜。
  `MtbProAuditRequiredGroups`、既定 `files,access,migration`）: 最小限の行も書けなければ `Policy::run` が 500 で断る。
  ヘッダやパラメータ由来の値は `Audit::_clean`（不正な UTF-8・4バイトの文字・長さ）を通してから入れる。
  **監査ログの中で `die` しない**（失敗は戻り値で返す。テストの `$SIG{__DIE__}` が eval の中の die でも失敗にする）
- **`$app->param(...)` を関数の引数に直接書くときは `scalar`**（リストで評価されて引数がずれる）
- **`my ($a, $b) = f() or return` と書かない。** リストの代入は要素数が値なので止まらない
- **`has_column` はメタ（カスタムフィールドの `field.*`）にも真を返す。** 列かメタかを分けるときは `is_meta_column` を先に見る
  （`objects sync` で、全記事のカスタムフィールドを「違う」と判定していた）
- README「実装の注意」の MT 本体の罠（`clear_cache`・`new_from_json`・`param('file')`）を踏まない

## テスト

**MT 本体のテスト基盤に乗せる**（`plugins/MtbPro/t/*.t`、`MT::Test::Env` と `MT::Test::DataAPI` の
`test_data_api`）。本体の CI と同じイメージで `make test`。機能を足したら、成功だけでなく
**断る側**（権限・有効化・不正な値）のケースも書く。CI（`.github/workflows/test.yml`）も同じ `make test`。

**Enterprise.pack（Movable Type Advanced）が要る動きは、ここのテストでは確かめられない**（テストの MT は GitHub 版で
Enterprise.pack が無い。`t/70_directory.t` は断り方と、どの MT でも動く部分だけ）。MTA は `../mt-launcher` で手元に立て
（`./launcher up mta && ./launcher up mta-ldap --keep`）、拡張側の `make e2e-mta` で確かめる。MT 側のコードは
`plugins/MtbPro` がそのままマウントされるので、直したら `./launcher up mta`（コンテナを作り直して読み直す）。

テストを書くときの罠（実際に踏んだ）:

- **パスの `:site_id` は `site => $blog`（オブジェクト）で渡す。** `test_data_api` は `:<名前>_id` を
  `$data->{<名前>}->id` で埋める。数値の `site_id => 1` は空になる（`/v7/sites//…`）
- **`is_superuser` は全ユーザーに効く**（`MT::Author::is_superuser` をまるごと差し替える）。
  新しい作成者の権限を見るケースは、呼ぶ人を一般ユーザーにして書く
- **応答の `author` に `id` は無い**（システム管理者でない人が呼ぶと表示名だけ）。DB を読んで確かめる
- **警告が1つでも出ると失敗する**（Test::FailWarnings）。`$app->param` のリスト評価もここで見つかった
- **`MT->model('log')->load(undef)` は system の種類しか返さない。** `{ class => '*' }` で引く
- **Webサービスパスワードはハッシュで保存される。** 確かめるのは `is_valid_api_password`
- 初期データ（db_data）のユーザー1は Melody。名前に頼らず `load(1)->name` で比べる

## 確認

```bash
make test
make deploy HOST=ec2-user@<host>            # schema_version を上げたら ADMIN=<管理者> も
export MTB_EXTENSIONS_PATH=../mtb-plugin-pro
mtb extensions check mtb-pro
```

エンドポイントを一通り叩く手順は拡張の `llm.md` の例がそのまま使える。叩いた結果は
`mtb audit-logs list --since <開始時刻>` で、全部が監査ログに残ったかまで確かめる。**一般ユーザーでの権限の
確認は、そのサイトの Data API を先に許可してから**行うこと（`mtb sites data-api update
<site> --enabled true`）。無効のままだと、本体が先に中身の無い 403 を返すので、こちらの
権限チェックを確かめたつもりで確かめていない（実際にそうなっていた）。
