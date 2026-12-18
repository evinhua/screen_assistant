#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export CLANG_MODULE_CACHE_PATH="$PWD/.build/ModulesCache"
exec swift scripts/quit-for-restart.swift "$PWD/dist/Screen Assistant.app" stop
