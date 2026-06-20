#!/bin/bash

# 1. Generate Go Models (Output directly maps to backend/internal/pb via module configuration)
protoc --go_out=. --go_opt=module=github.com/amalgamated-tools/fuente ./proto/health.proto

# 2. Generate Swift Models (Output overwrites your Xcode model file)
protoc --swift_out=./ios/Fuente/Models/proto ./proto/health.proto

echo "Protobufs compiled successfully for both Go and Swift!"