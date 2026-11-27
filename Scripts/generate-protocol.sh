#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
protoc -I Protocol --swift_out=Sources/DTelecomRTC/Protocol Protocol/livekit_models.proto Protocol/livekit_rtc.proto
