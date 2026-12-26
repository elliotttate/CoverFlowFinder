#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode-beta.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer
fi
metadata_test_build_dir=$(mktemp -d "${TMPDIR:-/tmp}/flowfinder-metadata-tests.XXXXXX")
trap 'rm -rf "$metadata_test_build_dir"' EXIT
source Tests/compile-regression.sh
compile_regression Tests/MetadataColumnsRegression.swift "$metadata_test_build_dir/metadata-regression" "$metadata_test_build_dir"
"$metadata_test_build_dir/metadata-regression"
