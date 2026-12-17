#!/usr/bin/env bash
set -euo pipefail

dir=.build/security
mkdir -p "$dir"
cp "${1:-Package.resolved}" "$dir/Package.resolved"
cd "$dir"
jq -e '
  {queries: [.pins[] |
    if .kind != "remoteSourceControl" or (.location | startswith("https://") | not) or
       (.state.version // "") == "" or (.state.revision // "") == ""
    then error("Expected versioned HTTPS Swift packages") else
      {package: {ecosystem: "SwiftURL", name: (.location | ltrimstr("https://") | rtrimstr(".git"))},
       version: .state.version}
    end
  ]} |
  if any(.queries[]; .package.name == "github.com/livekit/webrtc-xcframework") then .
  else error("Missing native WebRTC package") end' Package.resolved > inventory.json
curl -fsS --retry 3 --max-time 60 -H 'Content-Type: application/json' --data-binary @inventory.json \
  https://api.osv.dev/v1/querybatch -o osv.json
jq -er --slurpfile inventory inventory.json '
  $inventory[0].queries as $q |
  if (.results | type != "array" or length != ($q | length)) then error("Incomplete OSV response") else
    .results | to_entries[] | .key as $i |
    if (.value | type != "object" or has("error") or has("next_page_token")) then error("Incomplete OSV result") else
      "\($q[$i].package.name)@\($q[$i].version) \([.value.vulns[]?.id] | join(" "))"
    end
  end' osv.json
jq -e 'all(.results[]; (.vulns // []) == [])' osv.json >/dev/null || {
  echo "OSV reported affected runtime dependencies. Review osv.json before release." >&2
  exit 1
}
