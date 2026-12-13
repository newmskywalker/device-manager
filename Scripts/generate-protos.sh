#!/bin/zsh
# Regenerates Sources/EmulatorProtos from Protos/*.proto (copied from $ANDROID_SDK/emulator/lib).
# Builds protoc, protoc-gen-swift and protoc-gen-grpc-swift-2 from source in a temporary package.
set -euo pipefail
ROOT=${0:A:h:h}
TOOLS=${TOOLS_DIR:-$ROOT/.build/codegen-tools}
mkdir -p "$TOOLS/Sources/Dummy"
cat > "$TOOLS/Package.swift" <<'PKG'
// swift-tools-version:6.0
import PackageDescription
let package = Package(name: "codegen", platforms: [.macOS(.v15)],
  dependencies: [
    .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.31.0"),
    .package(url: "https://github.com/grpc/grpc-swift-protobuf.git", from: "2.0.0"),
  ],
  targets: [.target(name: "Dummy", dependencies: [.product(name: "SwiftProtobuf", package: "swift-protobuf")])])
PKG
echo "public let unused = 0" > "$TOOLS/Sources/Dummy/D.swift"
(cd "$TOOLS" && swift build -c release --product protoc && swift build -c release --product protoc-gen-swift && swift build -c release --product protoc-gen-grpc-swift-2)
B="$TOOLS/.build/release"
WKT="$TOOLS/.build/checkouts/swift-protobuf/Sources/protobuf/include"
OUT="$ROOT/Sources/EmulatorProtos"
rm -f "$OUT"/*.swift
cd "$ROOT/Protos"
"$B/protoc" -I . -I "$WKT" \
  --plugin=protoc-gen-swift="$B/protoc-gen-swift" --plugin=protoc-gen-grpc-swift="$B/protoc-gen-grpc-swift-2" \
  --swift_out="$OUT" --swift_opt=Visibility=Public \
  --grpc-swift_out="$OUT" --grpc-swift_opt=Visibility=Public,Server=false,Client=true \
  emulator_controller.proto snapshot.proto snapshot_service.proto
echo "Generated into $OUT"
