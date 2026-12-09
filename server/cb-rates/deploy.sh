#!/usr/bin/env bash
# Выкладка сборщика курсов центробанков на серверы из .release.local:
#   FIXXE_CB_HOSTS="user@host1 user@host2"   — первый собирает, остальные берут у него
#   server/cb-rates/deploy.sh [--run]          # --run — сразу собрать все банки
set -euo pipefail
cd "$(dirname "$0")/../.."
[ -f .release.local ] && . ./.release.local
[ -n "${FIXXE_CB_HOSTS:-}" ] || { echo "FIXXE_CB_HOSTS не задан в .release.local"; exit 1; }
read -r -a HOSTS <<< "$FIXXE_CB_HOSTS"
PRIMARY=${HOSTS[0]}
d=$(mktemp -d)
cp server/cb-rates/{collect.mjs,health.mjs,install.sh,fixxe-cb.service,fixxe-cb.timer,fixxe-cb-health.service,fixxe-cb-health.timer,nginx-fixxe-rates.conf,extra-ca.pem} web/cb.js "$d/"
cp tools/cb/banks.json "$d/cb-banks.json"
put() {
  ssh -o BatchMode=yes "$1" 'rm -rf /tmp/fixxe-cb-deploy && mkdir /tmp/fixxe-cb-deploy'
  scp -q -o BatchMode=yes "$d"/* "$1:/tmp/fixxe-cb-deploy/"
  # бот самопроверки: токен и чат только в файле root 600, через stdin — не в командной строке
  if [ -n "${FIXXE_TG_TOKEN:-}" ] && [ -n "${FIXXE_TG_CHAT:-}" ]; then
    printf 'FIXXE_TG_TOKEN=%s\nFIXXE_TG_CHAT=%s\n' "$FIXXE_TG_TOKEN" "$FIXXE_TG_CHAT" |
      ssh -o BatchMode=yes "$1" 'sudo install -m 600 -o root -g root /dev/stdin /etc/default/fixxe-cb-health'
  fi
}
keys=""
for h in "${HOSTS[@]:1}"; do
  put "$h"
  ssh -o BatchMode=yes "$h" "sudo bash /tmp/fixxe-cb-deploy/install.sh follower 'fixxe-cb-pub@${PRIMARY#*@}' && rm -rf /tmp/fixxe-cb-deploy"
  keys+="$(ssh -o BatchMode=yes "$h" 'sudo cat /var/lib/fixxe-cb/sync_key.pub')"$'\n'
done
put "$PRIMARY"
ssh -o BatchMode=yes "$PRIMARY" "sudo bash /tmp/fixxe-cb-deploy/install.sh primary '${keys%$'\n'}' && rm -rf /tmp/fixxe-cb-deploy"
if [ "${1:-}" = "--run" ]; then
  ssh -o BatchMode=yes "$PRIMARY" 'sudo systemctl start fixxe-cb.service'
  for h in "${HOSTS[@]:1}"; do ssh -o BatchMode=yes "$h" 'sudo systemctl start --no-block fixxe-cb.service'; done
fi
rm -rf "$d"
