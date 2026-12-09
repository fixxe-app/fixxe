#!/usr/bin/env bash
# Ставит или обновляет сборщик на сервере (запускается через deploy.sh, под sudo).
# Ожидает рядом: collect.mjs cb.js cb-banks.json extra-ca.pem *.service *.timer nginx-fixxe-rates.conf
#   install.sh primary ["<открытые ключи вторых серверов>"]  — собирает сам и отдаёт файлы
#   install.sh follower <user@первый сервер>                 — берёт файлы у первого, сам — только если тот молчит
set -euo pipefail
ROLE=${1:-primary}
cd "$(dirname "$0")"
NODE_VER=v22.12.0
if ! /opt/node/bin/node --version 2>/dev/null | grep -q "^$NODE_VER$"; then
  t=$(mktemp -d)
  curl -fsSL -o "$t/node.tar.xz" "https://nodejs.org/dist/$NODE_VER/node-$NODE_VER-linux-x64.tar.xz"
  curl -fsSL -o "$t/SHASUMS256.txt" "https://nodejs.org/dist/$NODE_VER/SHASUMS256.txt"
  want=$(grep " node-$NODE_VER-linux-x64.tar.xz\$" "$t/SHASUMS256.txt" | cut -d' ' -f1)
  [ "$(sha256sum "$t/node.tar.xz" | cut -d' ' -f1)" = "$want" ] || { echo "контрольная сумма Node не сошлась"; exit 1; }
  rm -rf /opt/node.new && mkdir /opt/node.new && tar xJf "$t/node.tar.xz" -C /opt/node.new --strip-components=1
  rm -rf /opt/node && mv /opt/node.new /opt/node && rm -rf "$t"
fi
id fixxe-cb >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin fixxe-cb
install -d -o fixxe-cb -g fixxe-cb -m 755 /var/www/fixxe-rates /var/lib/fixxe-cb
install -d -m 755 /opt/fixxe-cb
install -m 644 collect.mjs health.mjs cb.js cb-banks.json extra-ca.pem /opt/fixxe-cb/
install -m 644 fixxe-cb.service fixxe-cb.timer fixxe-cb-health.service fixxe-cb-health.timer /etc/systemd/system/
install -m 644 nginx-fixxe-rates.conf /etc/nginx/sites-available/fixxe-rates
ln -sf /etc/nginx/sites-available/fixxe-rates /etc/nginx/sites-enabled/fixxe-rates
if [ "$ROLE" = follower ]; then
  install -d -m 755 /etc/systemd/system/fixxe-cb.timer.d
  printf '[Timer]\nOnCalendar=\nOnCalendar=*:20,50\n' > /etc/systemd/system/fixxe-cb.timer.d/follower.conf
  printf 'CB_FOLLOW=%s\n' "$2" > /etc/default/fixxe-cb
  [ -f /var/lib/fixxe-cb/sync_key ] || sudo -u fixxe-cb ssh-keygen -q -t ed25519 -N '' -C fixxe-cb-follower -f /var/lib/fixxe-cb/sync_key
else
  rm -rf /etc/systemd/system/fixxe-cb.timer.d /etc/default/fixxe-cb
  if [ -n "${2:-}" ]; then
    # вход по ключу вторых серверов: только выдача tar каталога cb, ничего больше
    id fixxe-cb-pub >/dev/null 2>&1 || useradd --system --create-home --home-dir /var/lib/fixxe-cb-pub --shell /bin/sh fixxe-cb-pub
    install -d -o fixxe-cb-pub -g fixxe-cb-pub -m 700 /var/lib/fixxe-cb-pub/.ssh
    printf '%s\n' "$2" | sed 's|^|restrict,command="tar -C /var/www/fixxe-rates -cf - cb" |' > /var/lib/fixxe-cb-pub/.ssh/authorized_keys
    chown fixxe-cb-pub:fixxe-cb-pub /var/lib/fixxe-cb-pub/.ssh/authorized_keys; chmod 600 /var/lib/fixxe-cb-pub/.ssh/authorized_keys
  fi
fi
nginx -t && systemctl reload nginx
systemctl daemon-reload
systemctl enable --now fixxe-cb.timer fixxe-cb-health.timer
echo "✓ $(hostname) ($ROLE): node $(/opt/node/bin/node --version), $(python3 -c 'import json;print(len(json.load(open("/opt/fixxe-cb/cb-banks.json"))["banks"]))') банков"
