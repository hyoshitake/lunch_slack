# ひるとも（仮称）

人を誘う勇気がなくても、気軽に同僚とランチに行ける社内向けランチ募集サービス。

## 背景・目的

出社時に同僚とランチに行きたいと思っても、昼休みに直接声をかけることには心理的なハードルがある。行きたい店舗を登録して募集URLを発行し、Slackに自動投稿することで、参加希望者が自発的に回答できる仕組みを提供する。

## MVPの利用フロー

1. Slackアカウントでログインする。
2. 行きたい店舗を1件以上選択する（未登録の店舗は追加できる）。
3. 出発予定日時と募集締切日時を指定して募集を公開する。
4. 募集URLが発行され、固定のSlackチャンネルにIncoming Webhookで自動投稿される。
5. 同僚がURLを開き、Slackログイン後に参加したい店舗を複数選択して回答する。
6. 募集者が回答を確認し、店舗を決定して募集を締め切る。

## 技術構成

| 用途 | 技術 |
| --- | --- |
| フロントエンド | Vue 3 / TypeScript / Vite |
| ホスティング | Cloudflare Pages（静的SPA） |
| 認証 | Supabase Auth（Slack OIDC） |
| データベース | Supabase PostgreSQL |
| API | Supabase JS SDK / PostgREST / RPC |
| 認可 | PostgreSQL Row Level Security（RLS） |
| 秘密情報管理 | Supabase Vault |
| HTTP送信 | pg_net |
| Slack投稿 | Incoming Webhook |
| バージョン管理 | Git / GitHub |

Edge Functions、Cloudflare Pages Functions、Workers、独自バックエンドサーバーはMVPでは使用しない。サーバー側の業務処理はSQL関数とDBトリガーで実装する。

```mermaid
flowchart TD
    U[利用者] --> V[Cloudflare Pages / Vue 3]
    V --> A[Supabase Auth / Slack OIDC]
    V --> D[Supabase API / RPC / RLS]
    D --> P[PostgreSQL]
    P --> T[公開時のDBトリガー]
    S[Supabase Vault] --> T
    T --> N[pg_net]
    N --> W[Slack Incoming Webhook]
    W --> C[固定の募集チャンネル]
    C -->|募集URL| V
```

## 機能要件

### 募集者

- 店舗の登録・一覧表示・選択（店名、店舗URL）。
- 複数の候補店舗、出発予定日時、締切日時を指定して募集を作成する。
- 募集URLの表示・コピー。
- 募集公開時にSlackへ自動投稿する。
- 店舗別の参加希望者と人数を確認する。
- 店舗を決定して締め切る、または募集をキャンセルする。

### 参加者

- 募集URLから候補店舗と出発予定日時を確認する。
- 参加可能な店舗を複数選択して回答する。
- 締切前であれば回答の変更・取り消しができる。
- 確定店舗と募集状態を確認する。
- 不参加の回答は要求しない。

### Slack投稿例

```text
🍚 ○○さんがランチに行きたがっています！
出発予定：12:00
候補：ラーメン屋A、カレー屋B
募集締切：11:50
お店を見る・参加する： https://example.com/lunch/<uuid>
```

投稿先はWebhookに紐づく固定チャンネルとする。投稿者名は認証済みプロフィールから取得し、クライアントから任意の名前を指定させない。Webhookの制約上、投稿の更新・削除、個人DMはMVP対象外とする。

## データモデル（案）

全日時は `timestamptz` で保存し、画面では日本時間で表示する。主キーは原則UUID。

| テーブル | 主なカラム |
| --- | --- |
| profiles | id（auth.users参照）, slack_user_id, workspace_id, display_name |
| restaurants | id, workspace_id, name, url, created_by, created_at |
| lunch_events | id, workspace_id, organizer_id, departure_at, deadline_at, status, selected_candidate_id, created_at, published_at |
| lunch_candidates | id, lunch_event_id, restaurant_id |
| lunch_votes | candidate_id, user_id, created_at |
| private.slack_notifications | id, lunch_event_id, request_id, status, attempts, last_error, created_at |

- 募集状態：`draft`, `open`, `closed`, `cancelled`。
- 通知状態：`pending`, `queued`, `sent`, `failed`, `unknown`。
- `lunch_candidates` は募集IDと店舗IDの組み合わせを一意にする。
- `lunch_votes` は候補IDとユーザーIDの組み合わせを一意にする。
- 決定店舗は必ず当該募集の候補に含まれることをDBで保証する。
- 募集締切は出発予定日時以前とする。
- 同一ワークスペースの店舗・募集のみ関連付けられるよう制約またはSQL関数で検証する。

## 募集公開・Slack通知の設計

募集本体のINSERT直後では候補店舗が未登録の場合があるため、単純なINSERTトリガーではなく、募集が `draft` から `open` に遷移したときに通知を起動する。

1. 認証済みユーザーが `create_lunch` RPCを呼ぶ。
2. RPC内の同一トランザクションで募集と候補店舗を作成し、公開状態に変更する。
3. 公開トリガーが通知管理レコードを作成する（募集ごとに一意）。
4. VaultからWebhook URLを取得し、`net.http_post` で送信をキューに登録する。
5. pg_netのリクエストIDを通知管理レコードに保存する。
6. コミット後に非同期でSlackへ送信される。

`pg_net` のレスポンスは非同期かつ保持期間が有限のため、募集登録成功をSlack投稿成功とみなさない。MVPでは管理者が送信結果を確認し、必要時に再送できるようにする。自動監視・再送が必要になった場合はSupabase Cronで結果を回収する。タイムアウト等で送信成否が不明な場合は重複投稿の可能性があるため無条件に再送しない。

SQLの概念例（実際には権限・状態・入力検証を含む関数として実装する）：

```sql
select net.http_post(
  url := webhook_url,
  headers := jsonb_build_object('Content-Type', 'application/json'),
  body := jsonb_build_object('text', message)
);
```

## セキュリティ要件

- Slack OIDCで認証し、許可したSlackワークスペースの所属を信頼できる認証情報からサーバー側で検証する。実際に取得できるクレームを確認し、検証不能な場合はアクセスを拒否する。ユーザー編集可能なメタデータを認可に使用しない。
- Supabaseの公開対象テーブルすべてにRLSを設定し、未認証ユーザーおよび他ワークスペースからのアクセスを拒否する。
- 募集の変更・締切・キャンセルは募集者のみ許可する。
- 投票は本人のみ変更可能とし、公開中かつ締切前であることをDB側で検証する。締切処理と投票処理の競合も考慮する。
- Webhook URLはVaultに保存し、Vue、Vite環境変数、Git、ログ、公開APIに露出させない。
- Supabaseのservice_roleキーやDB接続情報をブラウザに渡さない。
- 通知用関数は必要最小限の権限で実行する。SECURITY DEFINERを使用する場合は固定search_path、完全修飾名、実行権限の明示的なREVOKE/GRANTを設定する。
- Vaultの復号ビュー、pg_netの内部テーブル・関数、通知管理テーブルへの一般ユーザーのアクセスを禁止する。
- 投稿先URL・アプリのベースURLはサーバー側の固定設定から取得する。任意URLへのHTTP送信機能を公開しない。
- Slack投稿に含めるユーザー入力はエスケープし、意図しないメンションやリンクを防ぐ。店舗URLはHTTP/HTTPSに制限する。
- 募集の連続作成によるSlackスパムを防ぐため、DB側で作成頻度を制限する。

## 画面・ルーティング（案）

| パス | 画面 |
| --- | --- |
| `/login` | Slackログイン |
| `/` | 募集一覧・新規募集への導線 |
| `/restaurants` | 店舗一覧・登録 |
| `/lunch/new` | 募集作成 |
| `/lunch/:id` | 募集詳細・回答・募集者向け締切操作 |
| `/auth/callback` | 認証コールバック（必要に応じて） |

スマートフォンでも利用しやすいレスポンシブUIとする。公開URLを未ログイン状態で開いた場合は、認証後に元の募集ページへ戻す。戻り先はアプリ内パスに限定する。

## ディレクトリ構成（案）

```text
.
├── README.md
├── .env.example
├── package.json
├── src/
│   ├── components/
│   ├── views/
│   ├── composables/
│   ├── router/
│   ├── types/
│   └── lib/supabase.ts
├── supabase/
│   ├── config.toml
│   ├── migrations/
│   └── tests/
└── tests/
```

## 開発・デプロイ手順（実装予定）

1. Node.js、npm、Supabase CLI、ローカルSupabase用のDockerを準備する。
2. Vue 3 / TypeScript / Viteプロジェクトを作成する。
3. Supabaseプロジェクトを作成し、Slack OIDCプロバイダーを設定する。
4. Slack Appを作成し、Incoming Webhooksを有効化して募集チャンネルに追加する。必要に応じて管理者の承認を得る。
5. DBマイグレーションでテーブル、RLS、RPC、トリガー、pg_net、Vaultを設定する。
6. Webhook URLをVaultに登録する。実値はマイグレーションやGitに含めない。
7. フロントエンドの環境変数を設定する。
8. GitHubリポジトリをCloudflare Pagesに接続し、ビルドコマンド `npm run build`、出力ディレクトリ `dist` を指定する。
9. Supabase AuthのSite URL・Redirect URLsを設定し、SPAの直接URLアクセスと認証後の遷移を確認する。

`.env.example` の想定内容：

```dotenv
VITE_SUPABASE_URL=
VITE_SUPABASE_PUBLISHABLE_KEY=
```

公開キーはRLSと組み合わせて使用する。Webhook URLはここに設定しない。

プロジェクト初期化後の想定コマンド：

```bash
npm install
npx supabase start
npx supabase db reset
npm run dev
npm run build
```

## Dockerでのフロントエンド開発

DockerとDocker Composeを用意し、次のコマンドで開発サーバーを起動する。

```bash
docker compose up --build
```

ブラウザで `http://localhost:5173` を開く。ソースコードの変更はコンテナに反映される。停止するには `Ctrl+C` の後に `docker compose down` を実行する。依存関係を変更した場合は、名前付きボリューム内のパッケージを更新するため、`docker compose run --rm app npm ci` を実行する。

Supabaseの接続先を使う場合は `.env.example` を `.env` にコピーして公開URLと公開キーを設定する。Composeが `.env` の値を読み取り、アプリコンテナに渡す。秘密情報は設定しない。Supabaseのローカル環境はこのComposeには含まれず、別途Supabase CLIで起動する。ブラウザからアクセスできるSupabaseのURLを設定すること。

## テスト・受け入れ条件

- [ ] 許可されたSlackユーザーのみログイン後にサービスを利用できる。
- [ ] 複数店舗を指定して募集を作成でき、共有URLを取得できる。
- [ ] 公開時に候補店舗を含むSlack投稿が1件キュー登録される。
- [ ] DBトランザクションのロールバック時には投稿が送信されない。
- [ ] 投稿失敗・成否不明を募集作成成功と区別できる。
- [ ] 参加者が複数店舗への回答を登録・変更・取り消しできる。
- [ ] 重複投票、締切後の投票、他人の投票変更をDBが拒否する。
- [ ] 募集者以外による締切・キャンセルを拒否する。
- [ ] 未認証・他ワークスペースからの直接APIアクセスを拒否する。
- [ ] Webhook URLや特権キーがビルド成果物・公開API・ログに含まれない。
- [ ] スマートフォンから募集URLを開いて回答できる。

## MVP対象外

- Slack上のボタンによる直接参加、投稿の更新・削除、DM通知。
- 自動締切、自動店舗決定、リアルタイム更新。
- 相互希望マッチング、毎朝の募集確認、地図API連携。
- 複数企業向けのSaaS化、課金機能。

## Codexへの開発方針

まずVueの初期化とDBマイグレーション・RLSテストを行い、認証、店舗管理、募集作成、投票、Slack通知の順に実装する。外部サービスの秘密情報はプレースホルダーを使用し、実際のSlack投稿はテスト用チャンネルで明示的に検証する。仕様変更や新たなバックエンド基盤の追加が必要な場合は、理由を提示してから進める。

## 参考資料

- [Cloudflare Pages](https://developers.cloudflare.com/pages/)
- [Supabase Slack認証](https://supabase.com/docs/guides/auth/social-login/auth-slack)
- [Supabase RLS](https://supabase.com/docs/guides/database/postgres/row-level-security)
- [Supabase Vault](https://supabase.com/docs/guides/database/vault)
- [Supabase pg_net](https://supabase.com/docs/guides/database/extensions/pg_net)
- [Slack Incoming Webhooks](https://docs.slack.dev/messaging/sending-messages-using-incoming-webhooks/)

## 開発状況

Vueの初期構成とDBの基本スキーマを作成済み。実装計画は [docs/implementation-plan.md](docs/implementation-plan.md) を参照。信頼できるSlackワークスペース検証が実装されるまで、RLSと権限設定により業務テーブルへのAPIアクセスはすべて拒否する。認証、業務RPC、Slack通知、各画面および外部サービス設定は未実装。DBテストはローカルSupabase起動後に `npx supabase test db` で実行する。
