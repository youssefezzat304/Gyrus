#!/bin/zsh
set -eu
cd "${0:A:h:h}"
history_test_build=$(mktemp -d /tmp/gyrus-history-tests.XXXXXX)
trap 'rm -rf "$history_test_build"' EXIT
sources=(Gyrus/**/*.swift)
sources=(${sources:#Gyrus/App/GyrusApp.swift})
swiftc -D DEBUG -o "$history_test_build/check" "${sources[@]}" Tests/History/main.swift
"$history_test_build/check" "${1:-$history_test_build}"
