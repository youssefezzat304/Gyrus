#!/bin/zsh
set -eu
cd "${0:A:h:h}"
image_test_build=$(mktemp -d /tmp/gyrus-images.XXXXXX)
trap 'rm -rf "$image_test_build"' EXIT
sources=(Gyrus/**/*.swift)
sources=(${sources:#Gyrus/App/GyrusApp.swift})
swiftc -D DEBUG -default-isolation MainActor -o "$image_test_build/check" "${sources[@]}" Tests/ImageDocuments/main.swift
"$image_test_build/check" "${1:-$image_test_build}"
