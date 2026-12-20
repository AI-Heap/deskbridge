#!/bin/sh
# Cross-build Windows .NET Framework binaries; runtime checks still need Windows.
set -eu
cd "$(dirname "$0")/.."
@@lower@@_dotnet=${@@upper@@_DOTNET:-dotnet}
@@lower@@_output=${1:-.build/windows-cross}
mkdir -p "$@@lower@@_output"
@@lower@@_output=$(cd "$@@lower@@_output" && pwd)
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
"$@@lower@@_dotnet" build client-windows/@@stem@@Agent.csproj --configuration Release \
    --output "$@@lower@@_output/agent" \
    -p:BaseIntermediateOutputPath="$@@lower@@_output/obj-agent/"
python3 scripts/build_windows_payload.py --agent "$@@lower@@_output/agent/@@stem@@Agent.exe" \
    --output "$@@lower@@_output/payload.zip" --version @@win_version@@ --build @@win_build@@
"$@@lower@@_dotnet" build client-windows/@@stem@@Agent.csproj --configuration Release \
    --output "$@@lower@@_output/setup" -p:AssemblyName=@@stem@@AgentSetup \
    -p:BaseIntermediateOutputPath="$@@lower@@_output/obj-setup/" \
    -p:InstallPayload="$@@lower@@_output/payload.zip"
printf '%s\n' 'Windows package built. Native runtime and installer acceptance require Windows.'
