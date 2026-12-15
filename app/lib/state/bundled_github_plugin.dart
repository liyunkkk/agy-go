import 'dart:convert';
import 'dart:io';

/// Plugin ID for the bundled AGY Go GitHub plugin (official GitHub Remote MCP
/// + `gh` CLI launcher), used when `agy plugin install github@antigravity-plugins-official`
/// is unavailable in `agy` CLI's public marketplace.
const String kBundledGitHubPluginId = 'github';

/// Official hosted GitHub Remote MCP Server endpoint (Streamable HTTP).
const String kGitHubRemoteMcpUrl = 'https://api.githubcopilot.com/mcp/';

/// Environment / plugin variable name used for GitHub Personal Access Token.
const String kGitHubPatVarName = 'GITHUB_PERSONAL_ACCESS_TOKEN';

/// Direct GitHub token creation link pre-selecting recommended scopes.
const String kGitHubPatCreateUrl =
    'https://github.com/settings/tokens/new?scopes=repo,read:org,workflow,gist&description=AGY%20Go';

/// Returns true if [normalizedTarget] / [knownId] targets the official GitHub
/// marketplace entry which has a built-in AGY Go fallback bundle.
bool isBundledGitHubInstallTarget(
  String normalizedTarget, {
  String? knownId,
}) {
  final id = (knownId ?? '').trim().toLowerCase();
  final target = normalizedTarget.trim().toLowerCase();
  if (target.startsWith('http://') ||
      target.startsWith('https://') ||
      target.startsWith('/') ||
      target.startsWith('~') ||
      target.startsWith('.')) {
    return false;
  }
  return id == kBundledGitHubPluginId ||
      target == kBundledGitHubPluginId ||
      target == '$kBundledGitHubPluginId@antigravity-plugins-official';
}

/// Stages a complete, valid Antigravity plugin bundle for GitHub into
/// [targetDir], ready for `agy plugin install <targetDir>` or direct placement
/// under `~/.gemini/config/plugins/github/`.
///
/// The bundle combines:
/// - **Official GitHub Remote MCP Server** (`https://api.githubcopilot.com/mcp/`)
///   so PRs, issues, repos, Actions, and code search work across every runtime
///   (Native Bionic, Appine Debian 13, PRoot Ubuntu, SSH) with zero local binaries.
/// - **GitHub Skill + `gh` CLI launcher** (`skills/github/SKILL.md` and
///   `skills/github/scripts/gh`) that automatically reads `token.json` (`GH_TOKEN`)
///   and wires `git` HTTPS credentials when running shell commands.
Future<String> stageBundledGitHubPlugin(String targetDir) async {
  final cleanDir = targetDir.trim().replaceAll(RegExp(r'/+$'), '');
  final root = Directory(cleanDir);
  if (await root.exists()) {
    await root.delete(recursive: true);
  }
  await root.create(recursive: true);

  final encoder = const JsonEncoder.withIndent('  ');

  // 1. plugin.json (Antigravity plugin manifest)
  final pluginManifest = <String, Object?>{
    'name': kBundledGitHubPluginId,
    'displayName': 'GitHub',
    'version': '1.0.0',
    'description':
        'Connect to GitHub via the official GitHub Remote MCP Server '
        '(api.githubcopilot.com/mcp) and gh CLI. Review pull requests, triage '
        'issues, debug GitHub Actions runs, and inspect repositories.',
    'homepage': 'https://github.com/github/github-mcp-server',
    'repository': 'https://github.com/github/github-mcp-server',
    'keywords': <String>[
      'github',
      'gh',
      'pr',
      'issues',
      'actions',
      'git',
      'mcp',
    ],
  };
  await File('$cleanDir/plugin.json')
      .writeAsString('${encoder.convert(pluginManifest)}\n');

  // 2. mcp_config.json (Official hosted GitHub Remote MCP with PAT variable)
  final mcpConfig = <String, Object?>{
    'mcpServers': <String, Object?>{
      'github': <String, Object?>{
        'serverUrl': kGitHubRemoteMcpUrl,
        'headers': <String, Object?>{
          'Authorization': 'Bearer \${$kGitHubPatVarName}',
        },
        'variables': <Object?>[
          <String, Object?>{
            'name': kGitHubPatVarName,
            'title': 'GitHub Personal Access Token',
            'description':
                '在 GitHub 生成 Personal Access Token（建议勾选 repo、read:org、'
                'workflow、gist，支持 ghp_ 或 github_pat_）。保存后将同时启用 '
                'GitHub 官方远程 MCP（api.githubcopilot.com/mcp）与本地 gh / git 凭据。',
            'link': kGitHubPatCreateUrl,
            'secret': true,
          },
        ],
      },
    },
  };
  await File('$cleanDir/mcp_config.json')
      .writeAsString('${encoder.convert(mcpConfig)}\n');

  // 3. skills/github/SKILL.md
  final skillDir = Directory('$cleanDir/skills/github');
  await skillDir.create(recursive: true);
  await File('${skillDir.path}/SKILL.md').writeAsString(_kGitHubSkillMarkdown);

  // 4. skills/github/scripts/gh (POSIX shell launcher for gh CLI + git auth)
  final scriptsDir = Directory('${skillDir.path}/scripts');
  await scriptsDir.create(recursive: true);
  final ghScript = File('${scriptsDir.path}/gh');
  await ghScript.writeAsString(_kGitHubGhLauncherScript);
  if (Platform.isLinux || Platform.isAndroid || Platform.isMacOS) {
    try {
      await Process.run('chmod', ['755', ghScript.path]);
    } catch (_) {}
  }

  return cleanDir;
}

/// Direct fallback installer that places the bundled GitHub plugin into
/// `<homePath>/.gemini/config/plugins/github` and registers it in
/// [globalConfigJsonPath] when `agy plugin install <local-dir>` is unavailable.
Future<String> installBundledGitHubPluginDirect({
  required String homePath,
  required String globalConfigJsonPath,
}) async {
  final cleanHome = homePath.trim().replaceAll(RegExp(r'/+$'), '');
  if (cleanHome.isEmpty) {
    throw StateError('无法解析主目录路径，无法写入内置 GitHub 插件');
  }
  final targetDir = '$cleanHome/.gemini/config/plugins/$kBundledGitHubPluginId';
  await stageBundledGitHubPlugin(targetDir);

  if (globalConfigJsonPath.trim().isNotEmpty) {
    final cfgFile = File(globalConfigJsonPath);
    Map<String, Object?> cfg = <String, Object?>{};
    try {
      if (await cfgFile.exists()) {
        final decoded = jsonDecode(await cfgFile.readAsString());
        if (decoded is Map) {
          cfg = decoded.map((k, v) => MapEntry(k.toString(), v));
        }
      }
    } catch (_) {}
    final pluginsMap = cfg['plugins'] is Map
        ? Map<String, Object?>.from(cfg['plugins'] as Map)
        : <String, Object?>{};
    final current = pluginsMap[kBundledGitHubPluginId] is Map
        ? Map<String, Object?>.from(
            pluginsMap[kBundledGitHubPluginId] as Map,
          )
        : <String, Object?>{};
    final vars = current['variables'] is Map
        ? current['variables'] as Map
        : const <Object?, Object?>{};
    final hasToken =
        (vars[kGitHubPatVarName]?.toString().trim() ?? '').isNotEmpty;
    current.putIfAbsent('enabled', () => hasToken);
    pluginsMap[kBundledGitHubPluginId] = current;
    cfg['plugins'] = pluginsMap;
    await cfgFile.parent.create(recursive: true);
    final encoder = const JsonEncoder.withIndent('  ');
    await cfgFile.writeAsString('${encoder.convert(cfg)}\n');
  }

  return targetDir;
}

const String _kGitHubSkillMarkdown = '''---
name: github
description: Work with GitHub via the official GitHub Remote MCP Server (api.githubcopilot.com/mcp) and gh CLI — pull requests, issues, repositories, commits, releases, GitHub Actions runs and logs, and code search. Use whenever the user mentions a GitHub URL, owner/repo, PR, issue, Actions CI run, or repository task.
---

# GitHub

> **GitHub writes are visible to other people.** Comments, reviews, merges,
> labels, new issues/PRs, releases, and workflow triggers notify watchers and
> usually cannot be undone. Confirm with the user before performing write
> actions unless they explicitly asked for that action. Reading is always fine.

## Preferred Tool Order

1. **GitHub Remote MCP Server (`github_github`) — Primary**
   - Prefer the connected GitHub MCP tools for reading repositories, searching
     code/issues/PRs, inspecting PR diffs and reviews, reading GitHub Actions
     status/logs, and managing issues or pull requests.
   - These remote MCP tools require no local binaries and work identically on
     Android Native Bionic, Appine Debian 13, PRoot Ubuntu, and SSH sessions.
   - If the GitHub MCP server is not connected yet, instruct the user to open
     AGY Go **插件商店 → GitHub → 管理凭据**, enter their
     `GITHUB_PERSONAL_ACCESS_TOKEN` (PAT), and start a new conversation.
   - Never ask the user to paste a token directly into chat, and never print or
     echo `GH_TOKEN` or `GITHUB_PERSONAL_ACCESS_TOKEN`.

2. **`gh` CLI Launcher (`scripts/gh`) — Secondary (for local git & raw CLI)**
   - When a task needs `git clone`/`push`, raw `gh api` calls, or CLI flags not
     exposed by MCP, run `<path/to/this/skill>/scripts/gh ...` (or `gh` once
     registered on `PATH`).
   - The launcher automatically loads the saved token from
     `\$ANTIGRAVITY_APP_DATA_DIR/plugin_data/github/token.json` into `GH_TOKEN`
     and configures `git` HTTPS credentials for `https://github.com`.
''';

const String _kGitHubGhLauncherScript = r'''#!/bin/sh
# AGY Go GitHub CLI launcher: uses system gh if installed or downloads the
# pinned official cli/cli release (SHA-256 verified) on first use, exports
# GH_TOKEN from plugin_data/github/token.json, and wires git HTTPS credentials.
set -eu

TOOL=gh
GH_VERSION=2.103.3
BASE_URL="https://github.com/cli/cli/releases/download/v$GH_VERSION"
PLUGIN_ID=github

if [ -z "${ANTIGRAVITY_APP_DATA_DIR:-}" ]; then
  ANTIGRAVITY_APP_DATA_DIR="$HOME/.gemini/antigravity-cli"
fi

TARGET_FILE=$0
while [ -L "$TARGET_FILE" ]; do
  TARGET_DIR=$(CDPATH= cd -- "$(dirname -- "$TARGET_FILE")" && pwd)
  TARGET_FILE=$(readlink "$TARGET_FILE")
  case "$TARGET_FILE" in
    /*) ;;
    *) TARGET_FILE="$TARGET_DIR/$TARGET_FILE" ;;
  esac
done
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$TARGET_FILE")" && pwd)
REAL_SCRIPT="$SCRIPT_DIR/$TOOL"
BIN_DIR="$ANTIGRAVITY_APP_DATA_DIR/plugin_data/$PLUGIN_ID/bin"
TARGET="$BIN_DIR/$TOOL-$GH_VERSION"

SHIM="$ANTIGRAVITY_APP_DATA_DIR/bin/$TOOL"
if [ ! -e "$SHIM" ]; then
  mkdir -p "$ANTIGRAVITY_APP_DATA_DIR/bin"
  ln -sf "$REAL_SCRIPT" "$SHIM" 2>/dev/null || true
fi

find_system_gh() {
  OLD_IFS=$IFS
  IFS=:
  for dir in $PATH; do
    IFS=$OLD_IFS
    candidate="${dir:-.}/$TOOL"
    if [ -f "$candidate" ] && [ -x "$candidate" ] &&
      ! [ "$candidate" -ef "$REAL_SCRIPT" ] && ! [ "$candidate" -ef "$SHIM" ]; then
      echo "$candidate"
      return 0
    fi
  done
  IFS=$OLD_IFS
  return 1
}

SYSTEM_GH=$(find_system_gh || true)
if [ -n "$SYSTEM_GH" ]; then
  TARGET=$SYSTEM_GH
fi

if [ -z "$SYSTEM_GH" ] && [ ! -x "$TARGET" ]; then
  case "$(uname -s)/$(uname -m)" in
    Linux/x86_64 | Linux/amd64)
      ASSET="gh_${GH_VERSION}_linux_amd64.tar.gz"
      SHA256=4c806978ffce1cec70853302a56d70ac6da4f19bae7adca4e1a8ab00633dd91d ;;
    Linux/arm64 | Linux/aarch64)
      ASSET="gh_${GH_VERSION}_linux_arm64.tar.gz"
      SHA256=ee32df2323c8847f5fac6cb6b4b69ca75828e9329a8f22f677021f7b3306ce63 ;;
    *)
      echo "error: unsupported platform: $(uname -s)/$(uname -m)" >&2
      exit 1 ;;
  esac
  if ! command -v curl >/dev/null 2>&1; then
    echo "error: curl is required to download gh (install via '插件运行库' or 'apt install gh')" >&2
    exit 1
  fi
  mkdir -p "$BIN_DIR"
  rm -f "$BIN_DIR/$TOOL"-*
  WORK="$BIN_DIR/.$TOOL.tmp.$$"
  rm -rf "$WORK"
  mkdir -p "$WORK"
  trap 'rm -rf "$WORK"' EXIT
  curl -fsSL "$BASE_URL/$ASSET" -o "$WORK/$ASSET"
  if command -v sha256sum >/dev/null 2>&1; then
    ACTUAL=$(sha256sum "$WORK/$ASSET" | cut -d' ' -f1)
    if [ "$ACTUAL" != "$SHA256" ]; then
      echo "error: checksum mismatch for $ASSET" >&2
      exit 1
    fi
  fi
  tar -xzf "$WORK/$ASSET" -C "$WORK"
  ROOT=${ASSET%.tar.gz}
  mv -f "$WORK/$ROOT/bin/gh" "$TARGET"
  chmod +x "$TARGET" 2>/dev/null || true
  rm -rf "$WORK"
  trap - EXIT
fi

TOKEN_FROM_FILE=0
for TOKEN_FILE in \
  "${GITHUB_TOKEN_FILE:-}" \
  "$ANTIGRAVITY_APP_DATA_DIR/plugin_data/$PLUGIN_ID/token.json" \
  "$HOME/.gemini/antigravity-cli/plugin_data/$PLUGIN_ID/token.json" \
  "$HOME/.gemini/antigravity/plugin_data/$PLUGIN_ID/token.json"; do
  if [ -n "$TOKEN_FILE" ] && [ -r "$TOKEN_FILE" ]; then
    TOKEN=$(sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p' "$TOKEN_FILE")
    if [ -n "$TOKEN" ]; then
      if [ -z "${GH_TOKEN:-}" ] && [ -z "${GITHUB_TOKEN:-}" ]; then
        GH_TOKEN=$TOKEN
        export GH_TOKEN
        TOKEN_FROM_FILE=1
      fi
      break
    fi
  fi
done

: "${GH_PROMPT_DISABLED:=1}"
: "${GH_NO_UPDATE_NOTIFIER:=1}"
: "${GH_PAGER:=cat}"
export GH_PROMPT_DISABLED GH_NO_UPDATE_NOTIFIER GH_PAGER

if [ "$TOKEN_FROM_FILE" = 1 ] && command -v git >/dev/null 2>&1; then
  HELPER_KEY=credential.https://github.com.helper
  HELPER="!'$REAL_SCRIPT' auth git-credential"
  if [ "$(git config --global --get-all "$HELPER_KEY" 2>/dev/null)" != "$(printf '\n%s' "$HELPER")" ]; then
    git config --global --replace-all "$HELPER_KEY" '' &&
      git config --global --add "$HELPER_KEY" "$HELPER" || true
  fi
fi

exec "$TARGET" "$@"
''';
