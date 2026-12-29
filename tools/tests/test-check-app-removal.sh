#!/usr/bin/env bash
# An app may only leave argocd/<env>/config.yaml with a declared reason: Argo CD
# deletes its workloads the moment it does.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
python3 "$here/tools/test_check_app_removal.py"
