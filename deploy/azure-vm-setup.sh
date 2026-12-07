#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Emir Zencircioğlu Blog — Azure Ubuntu 24.04 B1s Tek Komut Kurulum Scripti
# ==============================================================================
# Kullanım (VM üzerinde root / sudo ile):
#   curl -fsSL https://raw.githubusercontent.com/EmirZencircioglu/Emir-Zencircioglu-Blog/main/deploy/azure-vm-setup.sh | sudo bash
# ==============================================================================

REPO_URL="https://github.com/EmirZencircioglu/Emir-Zencircioglu-Blog.git"
APP_DIR="/opt/emir-blog"
STORAGE_DIR="/var/lib/emir-blog"
ENV_FILE="/etc/emir-blog.env"
LIVE_SOURCE_URL="${LIVE_SOURCE_URL:-https://emirzencircioglu.me}"
DOMAIN="${DOMAIN:-emirzencircioglu.me}"

echo "==> [1/7] Sistem paketleri ve Caddy kuruluyor..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq git python3 curl ca-certificates gnupg debian-keyring debian-archive-keyring apt-transport-https

if ! command -v caddy >/dev/null 2>&1; then
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' > /etc/apt/sources.list.d/caddy-stable.list
  apt-get update -qq
  apt-get install -y -qq caddy
fi

echo "==> [2/7] 1 GB Swap alanı kontrol ediliyor (B1s 1 GB RAM güvenliği)..."
if [ ! -f /swapfile ]; then
  fallocate -l 1G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=1024
  chmod 600 /swapfile
  mkswap /swapfile >/dev/null
  swapon /swapfile
  grep -q '/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

echo "==> [3/7] Blog kodu indiriliyor/güncelleniyor ($APP_DIR)..."
if [ -d "$APP_DIR/.git" ]; then
  git -C "$APP_DIR" pull --ff-only
else
  rm -rf "$APP_DIR"
  git clone --depth 1 "$REPO_URL" "$APP_DIR"
fi

echo "==> [4/7] Kalıcı veri dizini hazırlanıyor ($STORAGE_DIR)..."
mkdir -p "$STORAGE_DIR/data" "$STORAGE_DIR/uploads"

if [ ! -f "$STORAGE_DIR/data/content.json" ]; then
  echo "==> Canlı siteden ($LIVE_SOURCE_URL) mevcut içerik ve yüklenen dosyalar aktarılıyor..."
  python3 - "$LIVE_SOURCE_URL" "$STORAGE_DIR" <<'PYEOF' || true
import json, pathlib, re, sys, urllib.request

base_url = sys.argv[1].rstrip("/")
storage = pathlib.Path(sys.argv[2])
try:
    with urllib.request.urlopen(f"{base_url}/api/content", timeout=20) as resp:
        raw = resp.read().decode("utf-8")
    data = json.loads(raw)
    (storage / "data" / "content.json").write_text(
        json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    uploads = sorted(set(re.findall(r"/uploads/[A-Za-z0-9._-]+", raw)))
    for rel in uploads:
        fname = rel.split("/")[-1]
        with urllib.request.urlopen(f"{base_url}{rel}", timeout=20) as uresp:
            (storage / "uploads" / fname).write_bytes(uresp.read())
    print(f"Aktarım tamamlandı: content.json + {len(uploads)} dosya.")
except Exception as exc:
    print(f"Uyarı: Canlı aktarım atlandı ({exc}); repo varsayılanı kullanılacak.")
PYEOF
fi

if [ ! -f "$ENV_FILE" ]; then
  cat > "$ENV_FILE" <<EOF
STORAGE_DIR=$STORAGE_DIR
PORT=8000
EOF
  chmod 600 "$ENV_FILE"
fi

echo "==> [5/7] 7/24 systemd servisi oluşturuluyor (emir-blog.service)..."
cat > /etc/systemd/system/emir-blog.service <<EOF
[Unit]
Description=Emir Zencircioglu Personal Blog & Admin Server
After=network.target

[Service]
Type=simple
WorkingDirectory=$APP_DIR
EnvironmentFile=-$ENV_FILE
ExecStart=/usr/bin/python3 $APP_DIR/server.py --host 127.0.0.1 --port 8000
Restart=always
RestartSec=3
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now emir-blog
systemctl restart emir-blog

echo "==> [6/7] Yardımcı komutlar ve otomatik GitHub güncelleme zamanlayıcısı kuruluyor..."
cat > /usr/local/bin/update-blog <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
git -C /opt/emir-blog fetch -q origin main
LOCAL_REV="$(git -C /opt/emir-blog rev-parse HEAD)"
REMOTE_REV="$(git -C /opt/emir-blog rev-parse origin/main)"
if [ "$LOCAL_REV" != "$REMOTE_REV" ]; then
  git -C /opt/emir-blog pull --ff-only origin main
  systemctl restart emir-blog
  echo "Blog güncellendi ($LOCAL_REV -> $REMOTE_REV) ve yeniden başlatıldı."
else
  echo "Blog zaten güncel ($LOCAL_REV)."
fi
EOF
chmod +x /usr/local/bin/update-blog

cat > /etc/systemd/system/emir-blog-autodeploy.service <<'EOF'
[Unit]
Description=Emir Blog GitHub Auto-Deploy Check
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/update-blog
EOF

cat > /etc/systemd/system/emir-blog-autodeploy.timer <<'EOF'
[Unit]
Description=Check GitHub main branch every 60 seconds for blog updates

[Timer]
OnBootSec=30s
OnUnitActiveSec=60s
Unit=emir-blog-autodeploy.service

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now emir-blog-autodeploy.timer

cat > /usr/local/bin/enable-https <<EOF
#!/usr/bin/env bash
set -euo pipefail
cat > /etc/caddy/Caddyfile <<'CADDY'
www.$DOMAIN {
    redir https://$DOMAIN{uri} permanent
}

$DOMAIN {
    encode gzip zstd
    reverse_proxy 127.0.0.1:8000 {
        header_up X-Forwarded-Proto {scheme}
        header_up X-Forwarded-Host {host}
    }
}
CADDY
systemctl enable --now caddy
systemctl reload caddy
echo "HTTPS aktif edildi: https://$DOMAIN"
EOF
chmod +x /usr/local/bin/enable-https

echo "==> [7/7] Caddy ilk test modunda (HTTP :80) başlatılıyor..."
if [ ! -f /etc/caddy/Caddyfile ] || ! grep -q "$DOMAIN" /etc/caddy/Caddyfile; then
  cat > /etc/caddy/Caddyfile <<'EOF'
:80 {
    encode gzip zstd
    reverse_proxy 127.0.0.1:8000
}
EOF
fi
systemctl enable --now caddy
systemctl reload caddy

sleep 2
echo ""
echo "================================================================"
echo "KURULUM TAMAMLANDI!"
echo "Servis durumu: $(systemctl is-active emir-blog)"
echo "Caddy durumu:  $(systemctl is-active caddy)"
echo "Yerel test:    $(curl -fsS http://127.0.0.1:8000/api/content | head -c 80)..."
echo ""
echo "1) Önce tarayıcıdan http://<AZURE_PUBLIC_IP> ile siteyi test et."
echo "2) Domain DNS (A kaydı -> Azure IP) yönlendirdikten sonra çalıştır:"
echo "   sudo enable-https"
echo "================================================================"
