#!/usr/bin/env bash
set -euo pipefail

hw4_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
if [ "$#" -eq 0 ]; then
  set -- make test
fi

exec docker run --rm --network none \
  --user "$(id -u):$(id -g)" \
  --mount "type=bind,src=${hw4_root},dst=/workspace" \
  --workdir /workspace cs131-dev:latest \
  bash -lc 'eval "$(opam env)"; exec "$@"' hw4-docker "$@"
