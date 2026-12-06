#!/usr/bin/env bash
# ==============================================================================
# Panji MBG — All-in-One Production Setup & Migration Script (Ubuntu)
# ------------------------------------------------------------------------------
# Menyiapkan server Ubuntu baru dari nol sampai live:
#   1. Install dependencies (git, curl, sqlite3, nginx, Node.js + PM2, Go 1.22)
#   2. Clone repo dari GitHub ke /var/www/panji-mbg
#   3. Opsional restore database (data/app.db) dari /tmp/app.db atau SCP server lama
#   4. Compile native binary Go + pasang shortcut global `deploy-mbg`
#   5. Jalankan via PM2 + auto-start saat reboot
#   6. Setup Nginx Reverse Proxy (termasuk optimasi SSE /api/events)
#   7. Pasang cron backup harian SQLite (23:00 WIB) & smoke test healthcheck
#
# Cara pakai cepat:
#   DOMAIN="mbgpanji.my.id" bash setup-prod.sh
# Opsional sekaligus tarik DB dari server lama:
#   DOMAIN="mbgpanji.my.id" OLD_SERVER="ipangpangeran@IP_LAMA" bash setup-prod.sh
# Opsional aktifkan Certbot HTTPS langsung (jika tidak pakai Cloudflare SSL):
#   DOMAIN="mbgpanji.my.id" ENABLE_SSL="true" bash setup-prod.sh
# ==============================================================================

set -Eeuo pipefail

# --------------------- KONFIGURASI (bisa override via env) ---------------------
DOMAIN="${DOMAIN:-mbgpanji.my.id}"
REPO_URL="${REPO_URL:-https://github.com/ipangpangeran/mbg-panji.git}"
BRANCH="${BRANCH:-main}"
APP_DIR="${APP_DIR:-/var/www/panji-mbg}"
APP_NAME="${APP_NAME:-panji-mbg}"
APP_PORT="${APP_PORT:-8080}"
ADMIN_PIN="${ADMIN_PIN:-123456}"       # Dipakai hanya jika memulai DB baru
OLD_SERVER="${OLD_SERVER:-}"           # Contoh: ipangpangeran@103.xx.xx.xx
OLD_DB_PATH="${OLD_DB_PATH:-/var/www/panji-mbg/data/app.db}"
ENABLE_SSL="${ENABLE_SSL:-false}"      # true jika pakai Let's Encrypt Certbot langsung

export PATH="/usr/local/go/bin:$HOME/go/bin:/usr/local/bin:$PATH"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
NC='\033[0m'

step() { echo -e "\n${CYAN}==>${NC} ${GREEN}$*${NC}"; }
info() { echo -e "    $*"; }
warn() { echo -e "${YELLOW}⚠${NC} $*"; }
err()  { echo -e "${RED}✖${NC} $*" >&2; exit 1; }

if [[ "$(id -u)" -eq 0 ]]; then
  warn "Disarankan jalankan sebagai user non-root dengan akses sudo (mis. ubuntu/ipangpangeran)."
fi

echo -e "${GREEN}============================================================${NC}"
echo -e "${GREEN}  🚀 Panji MBG — Migrasi & Setup Server Production Ubuntu${NC}"
echo -e "${GREEN}  Domain : ${DOMAIN} | Dir : ${APP_DIR} | Port : ${APP_PORT}${NC}"
echo -e "${GREEN}============================================================${NC}"

# ------------------------------------------------------------------------------
# STEP 1: Update OS & Install Paket Dasar + Nginx + SQLite + Git
# ------------------------------------------------------------------------------
step "1/7 Menginstal paket sistem (git, curl, sqlite3, nginx, tzdata)..."
sudo apt-get update -y
sudo apt-get install -y ca-certificates curl git gnupg sqlite3 nginx tar
sudo timedatectl set-timezone Asia/Jakarta 2>/dev/null || true

# ------------------------------------------------------------------------------
# STEP 2: Install Node.js & PM2 (jika belum ada)
# ------------------------------------------------------------------------------
step "2/7 Mengecek Node.js & PM2..."
if ! command -v node >/dev/null 2>&1; then
  info "Menginstal Node.js 20 LTS..."
  curl -fsSL https://deb.nodesource.com/setup_20.x | sudo -E bash -
  sudo apt-get install -y nodejs
fi
if ! command -v pm2 >/dev/null 2>&1; then
  info "Menginstal PM2 secara global..."
  sudo npm install -g pm2
fi
info "Node $(node -v) | PM2 $(pm2 -v)"

# ------------------------------------------------------------------------------
# STEP 3: Install Go 1.22.10 (jika belum ada)
# ------------------------------------------------------------------------------
step "3/7 Mengecek Go toolchain..."
if ! command -v go >/dev/null 2>&1; then
  ARCH="$(dpkg --print-architecture 2>/dev/null || uname -m)"
  case "$ARCH" in
    amd64|x86_64) GO_ARCH="amd64" ;;
    arm64|aarch64) GO_ARCH="arm64" ;;
    *) err "Arsitektur $ARCH tidak didukung." ;;
  esac
  TMP_TAR="/tmp/go1.22.10.linux-${GO_ARCH}.tar.gz"
  info "Mengunduh Go 1.22.10 (${GO_ARCH})..."
  curl -fsSL "https://go.dev/dl/go1.22.10.linux-${GO_ARCH}.tar.gz" -o "$TMP_TAR"
  sudo rm -rf /usr/local/go
  sudo tar -C /usr/local -xzf "$TMP_TAR"
  sudo ln -sf /usr/local/go/bin/go /usr/local/bin/go
  rm -f "$TMP_TAR"
fi
info "$(go version)"

# ------------------------------------------------------------------------------
# STEP 4: Clone / Update Repository & Migrasi Database
# ------------------------------------------------------------------------------
step "4/7 Menyiapkan repository di ${APP_DIR}..."
sudo mkdir -p "$(dirname "$APP_DIR")"
if [[ ! -d "$APP_DIR/.git" ]]; then
  sudo mkdir -p "$APP_DIR"
  sudo chown -R "$(id -u):$(id -g)" "$APP_DIR"
  git clone -b "$BRANCH" "$REPO_URL" "$APP_DIR"
else
  sudo chown -R "$(id -u):$(id -g)" "$APP_DIR"
  cd "$APP_DIR"
  git fetch origin "$BRANCH"
  git pull --ff-only origin "$BRANCH"
fi

cd "$APP_DIR"
mkdir -p data backups
chmod +x deploy.sh

# Migrasi database SQLite jika tersedia
if [[ -f "/tmp/app.db" ]] && [[ ! -f "data/app.db" ]]; then
  info "Menemukan /tmp/app.db — memindahkan ke data/app.db..."
  mv -f /tmp/app.db data/app.db
  [[ -f "/tmp/app.db-wal" ]] && mv -f /tmp/app.db-wal data/app.db-wal
  [[ -f "/tmp/app.db-shm" ]] && mv -f /tmp/app.db-shm data/app.db-shm
elif [[ -n "$OLD_SERVER" ]]; then
  info "Menarik snapshot database dari server lama (${OLD_SERVER})..."
  ssh "$OLD_SERVER" "sqlite3 '${OLD_DB_PATH}' \".backup '/tmp/panji-mbg-migrate.db'\""
  scp "${OLD_SERVER}:/tmp/panji-mbg-migrate.db" data/app.db
  ssh "$OLD_SERVER" "rm -f /tmp/panji-mbg-migrate.db" || true
  info "Database berhasil dimigrasikan ke ${APP_DIR}/data/app.db"
elif [[ -f "data/app.db" ]]; then
  info "Menggunakan database existing di ${APP_DIR}/data/app.db"
else
  info "Database belum ada — akan dibuat otomatis saat start (PIN default: ${ADMIN_PIN})."
fi
chown -R "$(id -u):$(id -g)" data backups

# ------------------------------------------------------------------------------
# STEP 5: Compile Binary Go, Pasang Shortcut deploy-mbg & Jalankan PM2
# ------------------------------------------------------------------------------
step "5/7 Meng-compile binary Go & menjalankan PM2..."
GOTOOLCHAIN=local CGO_ENABLED=0 GOMAXPROCS=1 nice -n 19 \
  go build -trimpath -ldflags="-s -w" -o panji-mbg.new .
mv -f panji-mbg.new panji-mbg

sudo ln -sf "${APP_DIR}/deploy.sh" /usr/local/bin/deploy-mbg

# Sesuaikan PORT / ADMIN_PIN pada startup pertama via env jika non-default
if pm2 describe "$APP_NAME" >/dev/null 2>&1; then
  PORT="$APP_PORT" ADMIN_PIN="$ADMIN_PIN" pm2 restart "$APP_NAME" --update-env
else
  PORT="$APP_PORT" ADMIN_PIN="$ADMIN_PIN" pm2 start ecosystem.config.cjs --env production
fi
pm2 save

# Pastikan PM2 auto-start setelah server reboot
STARTUP_CMD="$(pm2 startup systemd -u "$(whoami)" --hp "$HOME" 2>/dev/null | grep -E 'sudo env PATH=' | tail -n 1 || true)"
if [[ -n "$STARTUP_CMD" ]]; then
  info "Mendaftarkan PM2 startup service saat reboot..."
  eval "$STARTUP_CMD" >/dev/null 2>&1 || warn "Jalankan manual jika perlu: $STARTUP_CMD"
  pm2 save >/dev/null 2>&1 || true
fi

# ------------------------------------------------------------------------------
# STEP 6: Konfigurasi Nginx Reverse Proxy (Support SSE Real-Time)
# ------------------------------------------------------------------------------
step "6/7 Mengkonfigurasi Nginx untuk ${DOMAIN} -> 127.0.0.1:${APP_PORT}..."
NGINX_CONF="/etc/nginx/sites-available/${APP_NAME}"
sudo tee "$NGINX_CONF" >/dev/null <<EOF
server {
    listen 80;
    server_name ${DOMAIN} www.${DOMAIN};

    client_max_body_size 4M;
    real_ip_header CF-Connecting-IP;

    # Dedicated SSE stream config (anti-buffering & long-lived connection)
    location = /api/events {
        proxy_pass http://127.0.0.1:${APP_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host              \$host;
        proxy_set_header X-Real-IP         \$remote_addr;
        proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Connection        "";
        proxy_buffering off;
        proxy_cache off;
        chunked_transfer_encoding off;
        proxy_read_timeout 24h;
    }

    location / {
        proxy_pass http://127.0.0.1:${APP_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host              \$host;
        proxy_set_header X-Real-IP         \$remote_addr;
        proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 60s;
    }
}
EOF

sudo ln -sf "$NGINX_CONF" "/etc/nginx/sites-enabled/${APP_NAME}"
if [[ -L /etc/nginx/sites-enabled/default ]] && [[ "${REMOVE_DEFAULT_NGINX:-false}" == "true" ]]; then
  sudo rm -f /etc/nginx/sites-enabled/default
fi
sudo nginx -t
sudo systemctl enable nginx
sudo systemctl reload nginx

# Buka firewall UFW jika aktif
if command -v ufw >/dev/null 2>&1 && sudo ufw status | grep -q "Status: active"; then
  sudo ufw allow 'Nginx Full' >/dev/null 2>&1 || true
fi

# Opsional Let's Encrypt SSL jika tidak berada di belakang Cloudflare Flexible SSL
if [[ "$ENABLE_SSL" == "true" ]]; then
  info "Menginstal Certbot SSL untuk ${DOMAIN}..."
  sudo apt-get install -y certbot python3-certbot-nginx
  sudo certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos --register-unsafely-without-email || \
    warn "Certbot gagal (pastikan DNS domain sudah mengarah ke IP server ini)."
fi

# ------------------------------------------------------------------------------
# STEP 7: Cron Backup Harian (23:00 WIB) & Verifikasi Akhir
# ------------------------------------------------------------------------------
step "7/7 Memasang backup harian & mengecek healthcheck..."
CRON_JOB="0 23 * * * mkdir -p ${APP_DIR}/backups && sqlite3 ${APP_DIR}/data/app.db \".backup '${APP_DIR}/backups/daily-\$(date +\\%F).db'\" && find ${APP_DIR}/backups -name 'daily-*.db' -mtime +14 -delete"
if ! (crontab -l 2>/dev/null | grep -Fq "${APP_DIR}/backups/daily-"); then
  (crontab -l 2>/dev/null; echo "$CRON_JOB") | crontab -
  info "Cron backup harian (23:00 WIB, retensi 14 hari) ditambahkan."
else
  info "Cron backup harian sudah terdaftar."
fi

READY=0
for i in {1..15}; do
  if curl -fsS "http://127.0.0.1:${APP_PORT}/healthz" >/dev/null 2>&1; then
    READY=1
    break
  fi
  sleep 0.5
done

echo ""
if [[ "$READY" -eq 1 ]]; then
  echo -e "${GREEN}============================================================${NC}"
  echo -e "${GREEN}  ✔ MIGRASI SELESAI! Panji MBG aktif di server baru 🚀${NC}"
  echo -e "${GREEN}============================================================${NC}"
  info "Health App   : $(curl -fsS "http://127.0.0.1:${APP_PORT}/healthz")"
  info "Health Nginx : $(curl -fsS -H "Host: ${DOMAIN}" "http://127.0.0.1/healthz")"
  info "Update next  : cukup jalankan perintah 'deploy-mbg'"
  echo ""
  pm2 status "$APP_NAME"
else
  err "Aplikasi belum merespons di port ${APP_PORT}. Cek 'pm2 logs ${APP_NAME}'."
fi
