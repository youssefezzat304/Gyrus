#!/bin/zsh
set -eu
cd "${0:A:h:h}"
history_test_build=$(mktemp -d /tmp/gyrus-incremental-history.XXXXXX)
trap 'rm -rf "$history_test_build"' EXIT
sources=(Gyrus/**/*.swift)
sources=(${sources:#Gyrus/App/GyrusApp.swift})
swiftc -D DEBUG -default-isolation MainActor -o "$history_test_build/check" "${sources[@]}" Tests/IncrementalHistory/main.swift
"$history_test_build/check"
