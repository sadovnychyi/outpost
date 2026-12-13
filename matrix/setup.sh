#!/usr/bin/env bash
set -euo pipefail

TUWUNEL_VERSION="v2.1.0"
MAUTRIX_VERSION="v0.2611.0"
DOMAIN="outpost.dmit.ro"
MATRIX_USER="@sadovnychyi:${DOMAIN}"
BRIDGES=(whatsapp signal meta instagram telegram)

mkdir -p "$HOME/.local/bin" "$HOME/.config/matrix/appservices" "$HOME/.local/share/matrix/tuwunel"
for name in "${BRIDGES[@]}"; do
  mkdir -p "$HOME/.config/matrix/$name" "$HOME/.local/share/matrix/$name"
done

if [ ! -x "$HOME/.local/bin/tuwunel" ]; then
  if ! command -v zstd >/dev/null 2>&1; then
    sudo apt-get update -qq && sudo apt-get install -y -qq zstd
  fi
  curl -fsSL "https://github.com/matrix-construct/tuwunel/releases/download/${TUWUNEL_VERSION}/${TUWUNEL_VERSION}-release-default-x86_64-v3-linux-gnu-tuwunel.zst" \
    | zstd -d > "$HOME/.local/bin/tuwunel.tmp"
  chmod +x "$HOME/.local/bin/tuwunel.tmp"
  mv "$HOME/.local/bin/tuwunel.tmp" "$HOME/.local/bin/tuwunel"
fi

download_bridge() {
  local name="$1" repo="$2" asset="$3"
  local dest="$HOME/.local/bin/mautrix-$name"
  if [ ! -x "$dest" ]; then
    curl -fsSL -o "$dest.tmp" "https://github.com/mautrix/${repo}/releases/download/${MAUTRIX_VERSION}/${asset}"
    chmod +x "$dest.tmp"
    mv "$dest.tmp" "$dest"
  fi
}

download_bridge whatsapp whatsapp mautrix-whatsapp-amd64
download_bridge signal signal mautrix-signal-amd64
download_bridge meta meta mautrix-meta-amd64
download_bridge instagram meta mautrix-instagram-amd64
download_bridge telegram telegram mautrix-telegram-amd64

if [ ! -x "$HOME/.local/bin/cloudflared" ]; then
  curl -fsSL -o "$HOME/.local/bin/cloudflared.tmp" \
    "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64"
  chmod +x "$HOME/.local/bin/cloudflared.tmp"
  mv "$HOME/.local/bin/cloudflared.tmp" "$HOME/.local/bin/cloudflared"
fi

umask 077

DP="$HOME/.config/matrix/appservices/doublepuppet.yaml"
if [ ! -f "$DP" ]; then
  AS_TOKEN=$(openssl rand -hex 32)
  HS_TOKEN=$(openssl rand -hex 32)
  cat > "$DP.tmp" <<EOF
id: doublepuppet
url:
as_token: ${AS_TOKEN}
hs_token: ${HS_TOKEN}
sender_localpart: doublepuppet_bot
rate_limited: false
namespaces:
  users:
    - regex: "^@.*:${DOMAIN//./\\\\.}$"
      exclusive: false
EOF
  mv "$DP.tmp" "$DP"
else
  AS_TOKEN=$(awk '/^as_token:/ {print $2}' "$DP")
fi

for name in "${BRIDGES[@]}"; do
  cfg="$HOME/.config/matrix/$name/config.yaml"
  reg="$HOME/.config/matrix/appservices/$name.yaml"
  if [ ! -f "$cfg" ]; then
    rm -f "$cfg.tmp"
    "$HOME/.local/bin/mautrix-$name" -e -c "$cfg.tmp" >/dev/null
    python3 - "$cfg.tmp" "$name" "$DOMAIN" "$MATRIX_USER" "$AS_TOKEN" <<'PY'
import pathlib
import sys

p = pathlib.Path(sys.argv[1])
name, domain, user, token = sys.argv[2:6]
s = p.read_text()
repls = [
    ("    address: http://example.localhost:8008", "    address: http://127.0.0.1:8008"),
    ("    domain: example.com", f"    domain: {domain}"),
    ("    type: postgres", "    type: sqlite3-fk-wal"),
    (
        "    uri: postgres://user:password@host/database?sslmode=disable",
        f"    uri: file:{pathlib.Path.home()}/.local/share/matrix/{name}/{name}.db?_txlock=immediate",
    ),
    (
        '        "*": relay\n        "example.com": user\n        "@admin:example.com": admin',
        f'        "*": relay\n        "{user}": admin',
    ),
    (
        "backfill:\n    # Whether to do backfilling at all.\n    enabled: false",
        "backfill:\n    # Whether to do backfilling at all.\n    enabled: true",
    ),
    (
        "    secrets:\n        example.com: as_token:foobar",
        f"    secrets:\n        {domain}: as_token:{token}",
    ),
]
if name == "whatsapp":
    repls.extend([
        ("    os_name: Mautrix-WhatsApp bridge", "    os_name: Linux"),
        ("    browser_name: unknown", "    browser_name: firefox"),
        ("        request_full_sync: false", "        request_full_sync: true"),
        ("            auto_request_media: true", "            auto_request_media: false"),
    ])
elif name == "signal":
    repls.append(("    device_name: mautrix-signal", "    device_name: Linux"))

for old, new in repls:
    assert old in s, f"{name}: missing expected snippet: {old!r}"
    s = s.replace(old, new, 1)
p.write_text(s)
PY
    mv "$cfg.tmp" "$cfg"
  fi
  if [ ! -f "$reg" ]; then
    "$HOME/.local/bin/mautrix-$name" -g -c "$cfg" -r "$reg" >/dev/null
  fi
  chmod 600 "$cfg" "$reg"
done

sudo loginctl enable-linger "$USER"
systemctl --user daemon-reload
systemctl --user enable tuwunel.service
systemctl --user restart tuwunel.service
for name in "${BRIDGES[@]}"; do
  if [ "$name" = "telegram" ] && grep -q '^    api_id: 12345$' "$HOME/.config/matrix/telegram/config.yaml"; then
    echo "Skipping mautrix@telegram: set api_id and api_hash in ~/.config/matrix/telegram/config.yaml first" >&2
    continue
  fi
  systemctl --user enable --now "mautrix@${name}.service"
done
systemctl --user enable --now cloudflared.service
