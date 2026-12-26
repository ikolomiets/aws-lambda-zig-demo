#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"

./tigerbeetle/tigerbeetle start --addresses=0.0.0.0:3000 --development \
    tigerbeetle/0_0.tigerbeetle 2>&1 | tee -a tigerbeetle/tigerbeetle.log
