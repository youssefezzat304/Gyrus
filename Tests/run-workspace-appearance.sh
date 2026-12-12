#!/bin/zsh
set -eu
cd "${0:A:h:h}"
workspace_test_build=$(mktemp -d /tmp/gyrus-appearance.XXXXXX)
trap 'rm -rf "$workspace_test_build"' EXIT
sources=(Gyrus/**/*.swift)
sources=(${sources:#Gyrus/App/GyrusApp.swift})
swiftc -D DEBUG -default-isolation MainActor -o "$workspace_test_build/check" "${sources[@]}" Tests/WorkspaceAppearanceRegression/main.swift
"$workspace_test_build/check" "${1:-$workspace_test_build}"
