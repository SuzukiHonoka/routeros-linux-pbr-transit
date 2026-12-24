#!/usr/bin/env bash
# Run the RouterOS scenarios on a Docker host with KVM, each in its own container and CHR.
# Usage: tests/chr/run.sh chr-<version>.img.zip [scenario...]
set -euo pipefail
zip=$(realpath "$1"); shift
repo=$(realpath "$(dirname "$0")/../..")
[ $# -gt 0 ] || { cd "$repo/tests/chr/scenarios"; set -- *.sh; }
docker build -q -t pbr-transit-chr "$repo/tests/chr" > /dev/null
pids=()
for scenario in "$@"; do
    name=$(basename "$scenario" .sh)
    docker run --rm --init --privileged --cpus 2 --memory 1g --name "pbr-chr-$name-$$" \
        -v "$repo:/repo:ro" -v "$zip:/chr.zip:ro" -v /lib/modules:/lib/modules:ro -e CHR_ZIP=/chr.zip pbr-transit-chr \
        bash -c '. /repo/tests/chr/lib.sh; bash /repo/tests/chr/lab.sh > /dev/null; boot; . "/repo/tests/chr/scenarios/$0.sh"; finish' "$name" 2>&1 |
        sed -u "s/^/[$name] /" &
    pids+=($!)
done
status=0
for pid in "${pids[@]}"; do wait "$pid" || status=1; done
exit $status
