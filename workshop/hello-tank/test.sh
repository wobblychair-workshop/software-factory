#!/usr/bin/env bash
set -euo pipefail
here="${BASH_SOURCE[0]%/*}"
[ "$(bash "$here/hello.sh")" = "hello from the workshop" ]
echo "PASS hello-tank"
