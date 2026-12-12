#!/bin/bash
# Builds the Mac side: build/usbproof. The iPhone app is built in Xcode (SorasUSBProof.xcodeproj).
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
swiftc -O -swift-version 5 -o build/usbproof Shared/*.swift Mac/*.swift
echo "built build/usbproof"
