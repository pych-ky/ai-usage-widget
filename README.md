# ai-usage-widget

This macOS desktop widget shows how much of each usage quota you have left and when it resets. It uses WidgetKit and a Python script that collects usage data from four official AI command-line tools.

- Claude Code (`claude`)
- Codex (`codex`)
- GitHub Copilot CLI (`copilot`)
- Antigravity CLI (`agy`)

## Requirements

- macOS 14 or later
- Xcode Command Line Tools (`swiftc`, `codesign`)
- Python 3
- Each CLI you want to monitor, installed and signed in

## Setup

### 1. Create the configuration file

Copy [config.example.json](config.example.json) to `config.json`, then edit the account list and display names. Git ignores `config.json` so you can keep personal account and command names local.

```sh
cp config.example.json config.json
```

### 2. Install the collector and schedule updates

```sh
./collector/install.sh
```

By default, the installer copies the collector and `config.json` to `~/Library/Application Support/ai-usage-widget/`. On subsequent runs, it keeps the installed configuration unless you pass a file path. It registers a LaunchAgent that runs the collector every ten minutes starting on the hour. It skips the hours you set in `quiet_hours`.

If you keep your configuration elsewhere, pass its path to the installer.

```sh
./collector/install.sh /path/to/your/config.json
```

To collect usage data immediately, run the collector once.

```sh
python3 "$HOME/Library/Application Support/ai-usage-widget/collect.py"
```

### 3. Build and register the widget

```sh
./widget/build.sh
```

Right-click the macOS desktop and choose **Edit Widgets**. Under **AI Usage**, look for **AI利用枠** (AI usage limits). The small widget shows the lowest current percentage for each account. Medium adds the quota name and reset time. With one account, medium can show all quotas. Large and extra large show individual quotas when space allows.

Click the widget or open **AI Usage** to see all quotas and the time until each known reset. Use the filters to find accounts below 50% or accounts with stale or failed readings. A clock marks a previous reading once its reset time has passed or the reading is at least 30 minutes old.

Choose **今すぐ更新** or press **⌘R** to run the installed collector, even during quiet hours. Opening the app alone reads the saved data.

## Customization

### Choose accounts, labels, and display order

After setup, edit `~/Library/Application Support/ai-usage-widget/config.json`. The widget lists accounts in the order they appear in the `accounts` array. To hide an account, set `"enabled": false` or remove its entry.

- `label` sets the heading on large and extra-large widgets.
- `short_label` sets the shorter name for account summaries.

### Display multiple Codex accounts

Add one entry per account with `"provider": "codex"`. Give each entry a unique `id` and choose its labels and profile.

- Set `codex_home` to the account's `CODEX_HOME` directory, such as `"~/.codex-work"`.
- If you switch accounts with a shell function or a different command, set `command` to its name and `use_login_shell` to `true`.
- To hide specific limits, add substrings of their IDs to `exclude_limit_ids`, for example `["individualLimit"]`.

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

### Set the GitHub Copilot working directory

When `copilot_workdir` is `null`, the collector uses the first existing directory in `trustedFolders` in `~/.copilot/config.json`. To use a specific directory, set `copilot_workdir` to a trusted folder or one of its subdirectories.

### Exclude Antigravity quotas

To keep specific model quotas out of both the widget and the saved data, set `exclude_bucket_prefixes` in the `antigravity` entry to an array of bucket ID prefixes, such as `["3p-"]`.

### Use an Antigravity account managed by Orca

Set `orca_account` in the `antigravity` entry to the account ID or email address. To find the ID, run `orca account list --agent antigravity`.

Keep Orca running. The collector reads the quota from Orca without launching `agy`. If the data is stale, Orca tries to refresh it.

### Pause collection during quiet hours

Set `quiet_hours` in `config.json` to pause scheduled collection. Use local hours from 0 to 23 for `start` and 0 to 24 for `end`. The installer rejects a full-day pause from 0 to 24.

See [config.example.json](config.example.json) for a 2 a.m. to 8 a.m. pause. To cross midnight, use `"start": 23, "end": 7`. Set `quiet_hours` to `null` to collect around the clock.

During quiet hours, the widget can mark saved readings as stale without running the collector.

After changing the schedule, run `./collector/install.sh` again to update the LaunchAgent. The widget reads the new settings without a rebuild.

### Change the data directory or bundle ID

Use environment variables to customize the data directory and identifiers. Set `DATA_DIR_REL` to the same directory as `AI_USAGE_DATA_DIR`, relative to your home directory. The build script uses it to generate the widget's sandbox permissions.

```sh
AI_USAGE_DATA_DIR="$HOME/Library/Application Support/my-ai-usage" \
LAUNCHAGENT_LABEL="local.my-ai-usage-collector" \
./collector/install.sh

DATA_DIR_REL="Library/Application Support/my-ai-usage" \
APP_BUNDLE_ID="local.my-ai-usage-widget" \
./widget/build.sh
```

### Install a prebuilt app on another Mac

On the build Mac, create a ZIP archive with the app bundle (`AI Usage.app` by default) at the top level.

```sh
ditto -c -k --keepParent "/Applications/AI Usage.app" ai-usage-widget.zip
```

Copy the archive to the repository root on the other Mac. To install and register the app without rebuilding it, pass the archive path in `AI_USAGE_WIDGET_ARCHIVE`.

```sh
AI_USAGE_WIDGET_ARCHIVE="$PWD/ai-usage-widget.zip" ./widget/build.sh
```

The CPU architecture, source files, `APP_NAME`, `APP_BUNDLE_ID`, and `DATA_DIR_REL` must match the original build. If any differ, the script stops with an error before installing the app. If a matching build is already installed, the script skips the archive.
