#!/bin/bash
set -euo pipefail

# --proto_path=proto so the input is referenced as "health.proto", keeping the
# generated Swift file directly in the output dir (protoc otherwise mirrors the
# input's directory structure).

# 1. Generate Go models (go_package + module option place the file in backend/internal/pb).
protoc --proto_path=proto \
  --go_out=./backend --go_opt=module=github.com/amalgamated-tools/fuente \
  health.proto

# 2. Generate Swift models (overwrites the Xcode model file in place).
protoc --proto_path=proto \
  --swift_out=./ios/Fuente/Fuente/Models/proto \
  health.proto

echo "Protobufs compiled successfully for both Go and Swift!"
