#!/bin/zsh
set -eu
cd "$(dirname "$0")"
if command -v node >/dev/null 2>&1; then
  LATEX_REVIEW_NODE="$(command -v node)"
elif [[ -x "$HOME/.cache/codex-runtimes/codex-primary-runtime/dependencies/node/bin/node" ]]; then
  LATEX_REVIEW_NODE="$HOME/.cache/codex-runtimes/codex-primary-runtime/dependencies/node/bin/node"
elif [[ -x /Applications/ChatGPT.app/Contents/Resources/node ]]; then
  LATEX_REVIEW_NODE=/Applications/ChatGPT.app/Contents/Resources/node
else
  print 'Node.js 22以降が必要です。インストールしてから再度起動してください。'
  read '?Enterで閉じます。'
  exit 1
fi
"$LATEX_REVIEW_NODE" scripts/start.mjs
