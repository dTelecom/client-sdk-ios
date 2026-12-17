#!/usr/bin/env bash
set -euo pipefail

version=${1:?Supply the released SwiftPM version}
revision=${2:?Supply the approved commit SHA}
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$revision" =~ ^[a-f0-9]{40}$ ]] || exit 2
consumer=$(mktemp -d)
trap 'rm -rf "$consumer"' EXIT
cat > "$consumer/Package.swift" <<SWIFT
// swift-tools-version: 5.10
import PackageDescription
let package = Package(
    name: "ReleaseCheck",
    platforms: [.iOS(.v15)],
    dependencies: [.package(url: "https://github.com/dTelecom/client-sdk-ios.git", exact: "$version")],
    targets: [.target(name: "ReleaseCheck", dependencies: [.product(name: "DTelecomRTC", package: "client-sdk-ios")])]
)
SWIFT
mkdir -p "$consumer/Sources/ReleaseCheck"
echo 'import DTelecomRTC' > "$consumer/Sources/ReleaseCheck/Check.swift"
swift package --package-path "$consumer" resolve
jq -e --arg version "$version" --arg revision "$revision" '
  any(.pins[]; .identity == "client-sdk-ios" and .state.version == $version and .state.revision == $revision)
' "$consumer/Package.resolved" >/dev/null || {
  echo "The published SwiftPM tag does not resolve to the approved revision." >&2
  exit 1
}
bash Scripts/audit.sh "$consumer/Package.resolved"
