#!/usr/bin/env bash
# Выкладка сборщика курсов центробанков на серверы из .release.local:
#   FIXXE_CB_HOSTS="user@host1 user@host2"
#   server/cb-rates/deploy.sh [--run]   # --run — сразу собрать все банки
set -euo pipefail
cd "$(dirname "$0")/../.."
[ -f .release.local ] && . ./.release.local
[ -n "${FIXXE_CB_HOSTS:-}" ] || { echo "FIXXE_CB_HOSTS не задан в .release.local"; exit 1; }
d=$(mktemp -d)
cp server/cb-rates/{collect.mjs,install.sh,fixxe-cb.service,fixxe-cb.timer,nginx-fixxe-rates.conf} web/cb.js "$d/"
cp tools/cb/banks.json "$d/cb-banks.json"
for h in $FIXXE_CB_HOSTS; do
  ssh -o BatchMode=yes "$h" 'rm -rf /tmp/fixxe-cb-deploy && mkdir /tmp/fixxe-cb-deploy'
  scp -q -o BatchMode=yes "$d"/* "$h:/tmp/fixxe-cb-deploy/"
  ssh -o BatchMode=yes "$h" 'sudo bash /tmp/fixxe-cb-deploy/install.sh && rm -rf /tmp/fixxe-cb-deploy'
  if [ "${1:-}" = "--run" ]; then ssh -o BatchMode=yes "$h" 'sudo systemctl start --no-block fixxe-cb.service'; fi
done
rm -rf "$d"
