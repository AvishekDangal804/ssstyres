#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# Shared frontend VPS — one-shot, idempotent host setup (Ubuntu 24.04).
#
#   scp -r deploy/vps <admin>@<vps>:~/frontend-vps
#   ssh <admin>@<vps> 'sudo bash ~/frontend-vps/bootstrap.sh'
#
# Safe to re-run after editing anything in this folder: it only (re)installs
# what is here and never touches the apps' own files in /opt/<app>.
#
# What it sets up:
#   • packages: Docker Engine + compose plugin, nginx, ufw, fail2ban,
#     unattended security upgrades
#   • kernel/network tuning for many concurrent connections, 2 GB swap
#   • one locked-down deploy user + /opt directory per site (GitHub Actions
#     SSHes in as these; keys in keys/)
#   • nginx: tuned main config, shared micro-cache + rate limits, one server
#     block per domain, catch-all that refuses unknown hosts
#   • Cloudflare: real visitor IPs in nginx, ports 80/443 open to Cloudflare
#     only, both refreshed weekly by a systemd timer
#   • self-signed placeholder TLS certs until the Cloudflare Origin
#     Certificates are installed (/etc/ssl/cloudflare/<domain>.{pem,key})
#
# Adding a site later: add its upstream (nginx/conf.d/frontend-common.conf),
# snippet + sites/<domain>.conf, a line in SITES/DOMAINS below, re-run.
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ "$(id -u)" -eq 0 ] || { echo "Run with sudo." >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive

# deploy user : app directory : public key file (relative to this folder)
SITES=(
  "ssstyres-deploy:/opt/ssstyres-frontend:keys/ssstyres-deploy.pub"
  "nova-informative-deploy:/opt/nova-informative:keys/nova-informative-deploy.pub"
)
DOMAINS=(ssstyres.com.au ssswheels.com.au)

step() { printf '\n\033[1m=== %s ===\033[0m\n' "$*"; }

# ── Packages ─────────────────────────────────────────────────────────────────
step "Packages"
apt-get update -q
apt-get -y -q -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade
apt-get -y -q install nginx ufw fail2ban python3-systemd unattended-upgrades \
  curl ca-certificates openssl

cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

# ── Docker ───────────────────────────────────────────────────────────────────
step "Docker"
if ! command -v docker >/dev/null 2>&1; then
  curl -fsSL https://get.docker.com | sh
fi
if [ ! -f /etc/docker/daemon.json ]; then
  mkdir -p /etc/docker
  # Log rotation for every container; live-restore keeps containers serving
  # while the Docker daemon itself is upgraded/restarted.
  cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" },
  "live-restore": true
}
EOF
  systemctl restart docker
fi
systemctl enable --now docker >/dev/null
docker compose version

# ── Swap + kernel tuning ─────────────────────────────────────────────────────
step "Swap and kernel tuning"
if ! swapon --show | grep -q .; then
  fallocate -l 2G /swapfile
  chmod 600 /swapfile
  mkswap /swapfile >/dev/null
  swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  echo "2 GB swap enabled."
fi

{
  echo "# Frontend VPS tuning (deploy/vps/bootstrap.sh)"
  echo "net.core.somaxconn = 65535"
  echo "net.ipv4.tcp_max_syn_backlog = 65535"
  echo "net.core.netdev_max_backlog = 16384"
  echo "net.ipv4.ip_local_port_range = 1024 65535"
  echo "net.ipv4.tcp_fin_timeout = 15"
  echo "net.ipv4.tcp_tw_reuse = 1"
  echo "net.ipv4.tcp_slow_start_after_idle = 0"
  echo "fs.file-max = 2097152"
  echo "vm.swappiness = 10"
  if modprobe tcp_bbr 2>/dev/null; then
    echo "net.core.default_qdisc = fq"
    echo "net.ipv4.tcp_congestion_control = bbr"
  fi
} > /etc/sysctl.d/99-frontend.conf
sysctl -q --system

# ── Deploy users ─────────────────────────────────────────────────────────────
step "Deploy users"
for entry in "${SITES[@]}"; do
  IFS=: read -r user dir keyfile <<< "$entry"
  if ! id "$user" >/dev/null 2>&1; then
    adduser --disabled-password --gecos "" "$user" >/dev/null
  fi
  # docker group = can run the app containers (effectively root on this host;
  # the matching private key lives only in that repo's GitHub Secrets).
  usermod -aG docker "$user"
  install -d -o "$user" -g "$user" -m 750 "$dir"
  install -d -o "$user" -g "$user" -m 700 "/home/$user/.ssh"
  # Key-only, no forwarding/tunnels. Rewritten each run, so keys/ is the truth.
  sed 's/^/no-port-forwarding,no-agent-forwarding,no-X11-forwarding /' "$KIT/$keyfile" \
    > "/home/$user/.ssh/authorized_keys"
  chown "$user:$user" "/home/$user/.ssh/authorized_keys"
  chmod 600 "/home/$user/.ssh/authorized_keys"
  echo "$user → $dir"
done

# ── TLS placeholders ─────────────────────────────────────────────────────────
step "TLS certificates"
install -d -m 755 /etc/ssl/cloudflare
for d in "${DOMAINS[@]}"; do
  if [ ! -f "/etc/ssl/cloudflare/$d.pem" ]; then
    openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
      -subj "/CN=$d" -addext "subjectAltName=DNS:$d,DNS:www.$d" \
      -keyout "/etc/ssl/cloudflare/$d.key" -out "/etc/ssl/cloudflare/$d.pem" 2>/dev/null
    echo "$d: self-signed placeholder (install the Cloudflare Origin Certificate)"
  else
    echo "$d: $(openssl x509 -in /etc/ssl/cloudflare/$d.pem -noout -issuer | sed 's/^issuer=//')"
  fi
  chmod 600 "/etc/ssl/cloudflare/$d.key"
done

# ── nginx ────────────────────────────────────────────────────────────────────
step "nginx"
[ -f /etc/nginx/nginx.conf.orig ] || cp /etc/nginx/nginx.conf /etc/nginx/nginx.conf.orig
install -m 644 "$KIT/nginx/nginx.conf" /etc/nginx/nginx.conf
install -m 644 "$KIT/nginx/conf.d/frontend-common.conf" /etc/nginx/conf.d/
install -m 644 "$KIT"/nginx/snippets/*.conf /etc/nginx/snippets/
# Snippets from earlier layouts (named after domains before the 2026-11-30 swap).
rm -f /etc/nginx/snippets/ssstyres-app.conf /etc/nginx/snippets/ssswheels-app.conf
rm -f /etc/nginx/sites-enabled/default
for f in "$KIT"/nginx/sites/*.conf; do
  name=$(basename "$f")
  install -m 644 "$f" "/etc/nginx/sites-available/$name"
  ln -sfn "/etc/nginx/sites-available/$name" "/etc/nginx/sites-enabled/$name"
done
install -d -o www-data -g www-data -m 700 /var/cache/nginx/frontend

install -m 755 "$KIT/bin/cloudflare-ip-sync" /usr/local/sbin/cloudflare-ip-sync
install -m 644 "$KIT/systemd/cloudflare-ip-sync.service" /etc/systemd/system/
install -m 644 "$KIT/systemd/cloudflare-ip-sync.timer"   /etc/systemd/system/
# Real-IP file must exist before nginx -t; the sync below fills it properly.
[ -f /etc/nginx/conf.d/cloudflare-realip.conf ] || echo "real_ip_header CF-Connecting-IP;" > /etc/nginx/conf.d/cloudflare-realip.conf

nginx -t
systemctl enable nginx >/dev/null
if systemctl is-active --quiet nginx; then systemctl reload nginx; else systemctl start nginx; fi

# ── Firewall ─────────────────────────────────────────────────────────────────
step "Firewall (ufw)"
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
# SSH stays open to all: GitHub-hosted runners deploy from changing IPs.
ufw allow OpenSSH >/dev/null
ufw --force enable >/dev/null
systemctl daemon-reload
/usr/local/sbin/cloudflare-ip-sync
systemctl enable --now cloudflare-ip-sync.timer >/dev/null
# Any plain "allow 80/443 from anywhere" rules would undo the Cloudflare-only setup.
ufw --force delete allow 80/tcp  >/dev/null 2>&1 || true
ufw --force delete allow 443/tcp >/dev/null 2>&1 || true
ufw --force delete allow 'Nginx Full' >/dev/null 2>&1 || true

# ── fail2ban ─────────────────────────────────────────────────────────────────
step "fail2ban"
cat > /etc/fail2ban/jail.d/frontend.local <<'EOF'
[DEFAULT]
ignoreip = 127.0.0.1/8 ::1
bantime  = 1h
findtime = 10m
maxretry = 5

[sshd]
enabled = true
backend = systemd
EOF
systemctl enable fail2ban >/dev/null
systemctl restart fail2ban

# ── Summary ──────────────────────────────────────────────────────────────────
step "Done"
echo "nginx:      $(systemctl is-active nginx)    docker: $(systemctl is-active docker)    fail2ban: $(systemctl is-active fail2ban)"
echo "ufw:        $(ufw status | head -1)  ($(ufw status | grep -c cloudflare-origin) Cloudflare rules)"
echo "swap:       $(swapon --show --noheadings | awk '{print $3}')"
echo "cc:         $(sysctl -n net.ipv4.tcp_congestion_control)"
[ -f /var/run/reboot-required ] && echo "NOTE: a reboot is required to finish package upgrades." || true
