#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/tests
xcrun swiftc Sources/Core/Models.swift Sources/UI/CatalogLoader.swift Tests/CatalogLoaderSelfTest.swift -o build/tests/catalog-loader
build/tests/catalog-loader
