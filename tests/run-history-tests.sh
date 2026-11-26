#!/bin/bash
# Compile and run the SQLite history tests against temporary fixture databases (never the real history).
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="$(mktemp -d)"
swiftc -O -o "$OUT/history-tests" AirBattery/BatteryInfo/BatteryHistory.swift AirBattery/BatteryInfo/HistoryChartData.swift tests/main.swift
"$OUT/history-tests"
