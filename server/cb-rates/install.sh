#!/usr/bin/env bash
# Ставит или обновляет сборщик на сервере (запускается через deploy.sh, под sudo).
# Ожидает рядом: collect.mjs cb.js cb-banks.json *.service *.timer nginx-fixxe-rates.conf
set -euo pipefail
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
install -m 644 collect.mjs cb.js cb-banks.json /opt/fixxe-cb/
install -m 644 fixxe-cb.service fixxe-cb.timer /etc/systemd/system/
install -m 644 nginx-fixxe-rates.conf /etc/nginx/sites-available/fixxe-rates
ln -sf /etc/nginx/sites-available/fixxe-rates /etc/nginx/sites-enabled/fixxe-rates
nginx -t && systemctl reload nginx
systemctl daemon-reload
systemctl enable --now fixxe-cb.timer
echo "✓ $(hostname): node $(/opt/node/bin/node --version), $(python3 -c 'import json;print(len(json.load(open("/opt/fixxe-cb/cb-banks.json"))["banks"]))') банков"
