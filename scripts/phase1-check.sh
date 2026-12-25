#!/bin/bash
# Буфер с уникальным именем, временные SQLite и UserDefaults.
# Реальные события и доступы проверяются отдельно в тестовой сессии macOS.
set -euo pipefail
cd "$(dirname "$0")/.."
exec make selftest
