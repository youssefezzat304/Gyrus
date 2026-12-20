#!/bin/zsh
set -eu
cd "${0:A:h:h}"
benchmark_build=$(mktemp -d /tmp/gyrus-history-benchmarks.XXXXXX)
trap 'rm -rf "$benchmark_build"' EXIT
sources=(Gyrus/**/*.swift)
sources=(${sources:#Gyrus/App/GyrusApp.swift})
swiftc -O -o "$benchmark_build/bench" "${sources[@]}" Tests/HistoryBenchmarks/main.swift
"$benchmark_build/bench" "$@"
