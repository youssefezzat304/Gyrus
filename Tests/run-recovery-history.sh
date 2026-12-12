#!/bin/zsh
set -eu
cd "${0:A:h:h}"
recovery_test_build=$(mktemp -d /tmp/gyrus-recovery.XXXXXX)
trap 'rm -rf "$recovery_test_build"' EXIT
sources=(Gyrus/**/*.swift)
sources=(${sources:#Gyrus/App/GyrusApp.swift})
swiftc -D DEBUG -default-isolation MainActor -o "$recovery_test_build/check" "${sources[@]}" Tests/RecoveryHistory/main.swift
"$recovery_test_build/check"
