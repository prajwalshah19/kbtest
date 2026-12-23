#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
swiftc -swift-version 5 -O -framework IOKit -framework CoreGraphics \
    -framework Foundation -o kbtest kbtest.swift
echo "built ./kbtest"
