#!/usr/bin/env bash
set -euo pipefail

region="$1"
bucket="$2"
public_ip="$3"
release="$4"
release_uri="s3://$bucket/deploy/$release"
app_dir=/opt/cloud-storage
certbot=/opt/cloud-storage-certbot/bin/certbot
cert_dir="/etc/letsencrypt/live/$public_ip"

dnf install -y java-17-amazon-corretto-headless nginx python3.12 python3.12-pip
install -d -m 0755 "$app_dir" /var/www/acme
if ! id cloud-storage >/dev/null 2>&1; then
  useradd --system --home-dir /var/lib/cloud-storage --shell /sbin/nologin cloud-storage
fi

umask 077
work_dir="$(mktemp -d)"
trap 'rm -rf -- "$work_dir"' EXIT
aws s3 cp "$release_uri/app.jar" "$work_dir/app.jar" --region "$region" --only-show-errors
if [[ ! -f /etc/cloud-storage.env ]]; then
  aws s3 cp "$release_uri/app.env" "$work_dir/app.env" --region "$region" --only-show-errors
  install -m 0600 "$work_dir/app.env" /etc/cloud-storage.env
fi
install -m 0644 "$work_dir/app.jar" "$app_dir/app.jar.new"
mv -f "$app_dir/app.jar.new" "$app_dir/app.jar"
umask 022

cat > /etc/systemd/system/cloud-storage.service <<'EOF'
[Unit]
Description=Cloud Based Storage web application
After=network-online.target
Wants=network-online.target

[Service]
User=cloud-storage
EnvironmentFile=/etc/cloud-storage.env
StateDirectory=cloud-storage
WorkingDirectory=/var/lib/cloud-storage
ExecStart=/usr/bin/java -Xmx768m -jar /opt/cloud-storage/app.jar --spring.profiles.active=cloud
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes

[Install]
WantedBy=multi-user.target
EOF

if [[ ! -x "$certbot" ]]; then
  python3.12 -m venv /opt/cloud-storage-certbot
  /opt/cloud-storage-certbot/bin/pip install 'certbot>=5.4,<6'
fi

cat > /etc/nginx/conf.d/cloud-storage-http.conf <<EOF
server {
    listen 80;
    server_name $public_ip;

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/acme;
    }

    location / {
        return 308 https://$public_ip\$request_uri;
    }
}
EOF
nginx -t
systemctl enable --now nginx
systemctl reload nginx

if [[ ! -s "$cert_dir/fullchain.pem" ]]; then
  "$certbot" certonly --non-interactive --agree-tos --register-unsafely-without-email \
    --cert-name "$public_ip" --preferred-profile shortlived --webroot \
    --webroot-path /var/www/acme --ip-address "$public_ip"
fi

cat > /etc/nginx/conf.d/cloud-storage-https.conf <<EOF
map \$http_origin \$cloud_storage_allowed_origin {
    default 0;
    "" 1;
    "https://$public_ip" 1;
}

server {
    listen 443 ssl;
    server_name $public_ip;
    ssl_certificate $cert_dir/fullchain.pem;
    ssl_certificate_key $cert_dir/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;

    if (\$cloud_storage_allowed_origin = 0) {
        return 403;
    }

    location ^~ /api/internal/ {
        return 404;
    }

    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_set_header Host $public_ip;
        proxy_set_header Forwarded "";
        proxy_set_header X-Forwarded-Host $public_ip;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-Port 443;
        proxy_set_header X-Forwarded-For \$remote_addr;
    }
}
EOF
nginx -t
systemctl reload nginx

cat > /etc/systemd/system/cloud-storage-certbot.service <<'EOF'
[Unit]
Description=Renew the Cloud Based Storage TLS certificate

[Service]
Type=oneshot
ExecStart=/opt/cloud-storage-certbot/bin/certbot renew --quiet --deploy-hook "/usr/bin/systemctl reload nginx"
EOF

cat > /etc/systemd/system/cloud-storage-certbot.timer <<'EOF'
[Unit]
Description=Check the Cloud Based Storage TLS certificate twice daily

[Timer]
OnCalendar=*-*-* 00,12:00:00
RandomizedDelaySec=20m
Persistent=true

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now cloud-storage-certbot.timer
systemctl enable cloud-storage
systemctl restart cloud-storage
for attempt in {1..90}; do
  if curl -fsS http://127.0.0.1:8080/actuator/health/readiness; then
    exit 0
  fi
  sleep 2
done
journalctl -u cloud-storage -n 30 --no-pager
exit 1
