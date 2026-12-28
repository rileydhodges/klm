#!/usr/bin/env bash

# Builds the KLM MCP server and its native helpers.
# Usage: mcp/build.sh [output directory]

set -euo pipefail

cd "$(dirname "$0")/.."
KLM_MCP_OUTPUT="${1:-$HOME/Library/Application Support/KLM MCP/bin}"
KLM_MCP_STAGING="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/klm-mcp.XXXXXX")"
trap '/bin/rm -rf "$KLM_MCP_STAGING"' EXIT

dart compile exe mcp/klm_mcp.dart -o "$KLM_MCP_STAGING/klm-mcp"
xcrun swiftc -O \
  macos/Runner/Native/AdministratorHelper.swift \
  macos/Runner/Native/ClassicOrderStore.swift \
  macos/KontaktLibraryHelper/KontaktHelperService.swift \
  mcp/native/main.swift \
  -o "$KLM_MCP_STAGING/klm-helper"
xcrun swiftc -O \
  macos/KontaktLibraryHelper/KontaktHelperService.swift \
  macos/KontaktLibraryHelper/main.swift \
  -o "$KLM_MCP_STAGING/KontaktLibraryHelper"

/bin/mkdir -p "$KLM_MCP_OUTPUT"
/bin/mv -f "$KLM_MCP_STAGING"/* "$KLM_MCP_OUTPUT/"
/usr/bin/printf 'Built: %s\n' "$KLM_MCP_OUTPUT/klm-mcp"
