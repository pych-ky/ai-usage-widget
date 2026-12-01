# ai-usage-widget

macOS のデスクトップウィジェット（WidgetKit）で、AI CLI ツールの利用枠残量とリセット時刻を一覧表示するツールです。

対応している公式 CLI は次の 4 種類です。

- Claude Code (`claude`)
- Codex (`codex`)
- GitHub Copilot CLI (`copilot`)
- Antigravity CLI (`agy`)

## 前提環境

- macOS 14 以降
- Xcode Command Line Tools (`swiftc`, `codesign`)
- Python 3
- 表示したい各公式 CLI がインストール済みかつログイン済みであること

## セットアップ

### 1. 設定ファイルを作成する

`config.example.json` を `config.json` にコピーし、表示名や利用するアカウントを編集します。`config.json` は `.gitignore` の対象のため、個別のアカウント名やコマンド名は Git に含めずに管理できます。

```sh
cp config.example.json config.json
```

### 2. 収集スクリプトと定期実行を配置する

```sh
./collector/install.sh
```

既定では `~/Library/Application Support/ai-usage-widget/` に収集スクリプトと `config.json` を配置し、毎時 05・15・25・35・45・55 分に実行する LaunchAgent を登録します。別の場所で管理している設定ファイルを適用する場合は、パスを引数に渡します。

```sh
./collector/install.sh /path/to/your/config.json
```

初回データをすぐ取得する場合は次を実行します。

```sh
python3 "$HOME/Library/Application Support/ai-usage-widget/collect.py"
```

### 3. ウィジェットをビルドして登録する

```sh
./widget/build.sh
```

ビルド後、macOS のデスクトップを右クリックして「ウィジェットを編集」を開き、「AI利用枠」から中・大・特大のいずれかを追加します。

## カスタマイズ

### 表示名・並び順・対象の変更

`config.json` の `accounts` 配列の順番がそのままウィジェットの表示順です。使わないツールは `"enabled": false` にするか配列から削除します。セットアップ後に設定を変更する場合は `~/Library/Application Support/ai-usage-widget/config.json` を編集します。

- `label`: 大・特大ウィジェットの見出しに使う表示名
- `short_label`: 中ウィジェットの短縮表示名

### 複数の Codex アカウントを並べる

`provider` を `"codex"` にした項目を複数追加すると、任意のラベルとプロファイルで並べて表示できます。

- `codex_home`: アカウント別の `CODEX_HOME` ディレクトリを指定します（例: `"~/.codex-work"`）。
- `command` / `use_login_shell`: シェルの関数や別コマンドで切り替えている場合は、`command` にコマンド名、`use_login_shell` に `true` を指定します。
- `exclude_limit_ids`: 表示から除外したい limit ID の部分一致文字列を配列で指定します（例: `["individualLimit"]`）。

```json
{
  "id": "codex-work",
  "provider": "codex",
  "label": "Codex (Work)",
  "short_label": "Work Codex",
  "command": "codex",
  "codex_home": "~/.codex-work",
  "use_login_shell": false,
  "exclude_limit_ids": [],
  "enabled": true
}
```

### GitHub Copilot の作業ディレクトリ指定

未指定（`null`）のときは `~/.copilot/config.json` の `trustedFolders` から最初に存在するディレクトリを使います。特定のディレクトリを固定したい場合は `copilot_workdir` にパスを指定します。

### Antigravity CLI の除外バケット指定

特定のモデル枠を表示・保存対象から除きたい場合は、`antigravity` 項目の `exclude_bucket_prefixes` に前方一致の接頭辞を配列で指定します（例: `["3p-"]`）。

### 保存先や Bundle ID を変える

環境変数でデータ保存先やアプリ識別子を変更できます。ウィジェットのサンドボックス権限も `DATA_DIR_REL` に合わせて自動生成されます。

```sh
AI_USAGE_DATA_DIR="$HOME/Library/Application Support/my-ai-usage" \
LAUNCHAGENT_LABEL="local.my-ai-usage-collector" \
./collector/install.sh

DATA_DIR_REL="Library/Application Support/my-ai-usage" \
APP_BUNDLE_ID="local.my-ai-usage-widget" \
./widget/build.sh
```
