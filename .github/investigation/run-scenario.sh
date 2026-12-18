#!/usr/bin/env bash
# Usage: run-scenario.sh <label> <testfx checkout> <results dir> <runs>
set -u
label=$1
repo=$(cd "$2" && pwd)
results=$3
runs=${4:-3}
script_dir=$(cd "$(dirname "$0")" && pwd)
dotnet="$repo/.dotnet/dotnet"
# Hosted macOS runners have no system .NET; run everything on the checkout's runtime.
export DOTNET_ROOT="$repo/.dotnet" PATH="$repo/.dotnet:$PATH" DOTNET_MULTILEVEL_LOOKUP=0
shipping="$repo/artifacts/packages/Debug/Shipping"
mkdir -p "$results"
summary="$results/scenario-summary.txt"
: > "$summary"

version=$(ls "$shipping" | sed -n 's/^MSTest\.TestAdapter\.\([0-9].*\)\.nupkg$/\1/p' | head -n 1)
echo "label=$label MSTest version=$version" | tee -a "$summary"
if [ -z "$version" ]; then
  echo "No MSTest.TestAdapter package in $shipping" | tee -a "$summary"
  ls -la "$shipping" >> "$summary" 2>&1 || true
  exit 1
fi

work="$RUNNER_TEMP/scenario-$label"
rm -rf "$work"
cp -R "$script_dir/ContentionScenario" "$work"
cat > "$work/NuGet.config" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<configuration>
  <packageSources>
    <clear />
    <add key="local" value="$shipping" />
    <add key="dotnet-public" value="https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet-public/nuget/v3/index.json" />
  </packageSources>
</configuration>
EOF

export NUGET_PACKAGES="$RUNNER_TEMP/nuget-$label"
if ! "$dotnet" build "$work/ContentionScenario.csproj" -c Release -p:MSTestVersion="$version" > "$results/scenario-build.log" 2>&1; then
  echo "scenario build FAILED" | tee -a "$summary"
  tail -n 40 "$results/scenario-build.log" >> "$summary"
  exit 1
fi
app_dir="$work/bin/Release/net10.0"
tools="$RUNNER_TEMP/tools"
"$dotnet" tool install dotnet-dump --tool-path "$tools" > "$results/dotnet-dump-install.log" 2>&1 || true

overall=0
for run in $(seq 1 "$runs"); do
  prefix="$results/run$run"
  export SCENARIO_STATUS_FILE="$prefix.status"
  : > "$SCENARIO_STATUS_FILE"
  (cd "$app_dir" && exec ./ContentionScenario --settings live.runsettings > "$prefix.stdout" 2> "$prefix.stderr") &
  pid=$!
  waited=0
  timed_out=0
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$waited" -ge 180 ]; then
      timed_out=1
      if [ -x "$tools/dotnet-dump" ]; then
        # Record which threads own and wait for which locks before killing the hung host.
        DOTNET_ROLL_FORWARD=Major "$tools/dotnet-dump" collect -p "$pid" --type Heap -o "$prefix.dmp" > "$prefix.dump.log" 2>&1 || true
        DOTNET_ROLL_FORWARD=Major "$tools/dotnet-dump" analyze "$prefix.dmp" -c "clrthreads" -c "syncblk" -c "clrstack -all" -c "exit" > "$prefix.sos.txt" 2>&1 || true
        rm -f "$prefix.dmp"
      fi
      ps -o pid,ppid,stat,etime,command -g "$pid" > "$prefix.ps" 2>&1 || ps aux > "$prefix.ps" 2>&1 || true
      pkill -9 -P "$pid" 2>/dev/null || true
      kill -9 "$pid" 2>/dev/null || true
      break
    fi
    sleep 1
    waited=$((waited + 1))
  done
  wait "$pid"
  exit_code=$?
  test_markers=$(grep -c 'SCENARIO_FINAL_TEST_MARKER' "$prefix.stdout" || true)
  exit_markers=$(grep -c 'SCENARIO_FINAL_EXIT_MARKER' "$prefix.stdout" || true)
  last_status=$(tail -n 1 "$SCENARIO_STATUS_FILE" | cut -d' ' -f2-)
  verdict=PASS
  if [ "$timed_out" -eq 1 ] || [ "$exit_code" -ne 0 ] || [ "$test_markers" -lt 1 ] || [ "$exit_markers" -lt 1 ]; then
    verdict=FAIL
    overall=1
  fi
  echo "run $run: $verdict timed_out=$timed_out exit=$exit_code seconds=$waited test_marker_lines=$test_markers exit_marker_lines=$exit_markers last_status='$last_status'" | tee -a "$summary"
  # On the unfixed build a hang is the expected outcome; one is enough evidence.
  if [ "$timed_out" -eq 1 ]; then
    break
  fi
done

exit $overall