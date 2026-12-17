# Dependency checks and SwiftPM releases

Swift package security scans the committed `Package.resolved` daily and on pull requests, main pushes and manual runs. Run `bash Scripts/audit.sh` from the repository root with jq and curl installed. Each versioned Git dependency goes to [OSV](https://google.github.io/osv.dev/post-v1-querybatch/) as a SwiftURL package. A finding, failed request, partial response or unsupported pin stops the check. Review the inventory and advisory IDs in the workflow artifact.

Pull requests and release preflights also resolve the exact lockfile with SwiftPM. This fetches the WebRTC archive and checks its SHA-256 against the upstream manifest. The daily scan uses the lockfile alone.

## Before creating a tag

1. Review the proposed dependency commits and any changes to the binary URL and SHA-256. Match the [LiveKit WebRTC release](https://github.com/livekit/webrtc-xcframework/releases) to its underlying WebRTC revision. Check upstream security fixes and [Chrome security releases](https://chromereleases.googleblog.com/) for affected native code. OSV may miss vulnerabilities inside a precompiled XCFramework. Record the review and coordinate changes with Android and React Native.
2. Run **Swift package security** manually on the candidate branch with both inputs empty. Confirm the run SHA matches the reviewed commit. Require the Swift SDK and Rooms simulator suite on that same commit. Test joining a room, publishing audio and video, reconnecting and encrypted media on devices before approving a native upgrade.
3. Save the exact commit, inventory, WebRTC checksum and test evidence with the release record. Workflow artifacts expire after 30 days. Obtain explicit release approval for the version and commit. Publish an immutable, signed SemVer tag for that commit using an authorized maintainer account. No workflow creates tags.

## After publication

Run **Swift package security** manually with the released version and the approved 40-character commit SHA. Alternatively run `bash Scripts/verify-release.sh VERSION COMMIT_SHA`. A temporary SwiftPM consumer resolves the exact public version, compares its revision with the approved commit and scans the resulting pins. Keep the evidence and verify an iOS app built against the public tag can join a room before announcing it.
