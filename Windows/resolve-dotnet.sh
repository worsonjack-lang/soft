#!/usr/bin/env bash
# Shared SDK resolver. Installed SDKs are fine; the task's isolated cache is only a fallback.
if [[ -n "${DOTNET:-}" && -x "${DOTNET}" ]]; then
  return 0 2>/dev/null || exit 0
fi
if [[ -x "$HOME/.cache/codexlink-dotnet/dotnet" ]]; then
  DOTNET="$HOME/.cache/codexlink-dotnet/dotnet"
elif command -v dotnet >/dev/null 2>&1; then
  DOTNET="$(command -v dotnet)"
else
  echo "未找到 .NET SDK。请安装 .NET 10 SDK，或用 DOTNET=/path/to/dotnet 指定。" >&2
  return 1 2>/dev/null || exit 1
fi
export DOTNET
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
export DOTNET_CLI_HOME="${DOTNET_CLI_HOME:-$HOME/.cache/codexlink-dotnet-home}"
