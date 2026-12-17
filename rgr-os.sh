#!/usr/bin/env bash
set -euo pipefail

domain=${1:-}
if [[ ! "$domain" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?\.local$ ]]; then
    printf '%s\n' 'Вкажи локальну адресу латиницею, наприклад imya-prizvyshche.local.' >&2
    exit 1
fi

project_dir="$HOME/rgr-os"
if [[ -e "$project_dir" ]]; then
    printf '%s\n' "Папка $project_dir вже існує. Для повторного запуску виконай:" \
        'cd ~/rgr-os && sudo docker compose up -d' >&2
    exit 1
fi

sudo docker compose version
sudo docker info >/dev/null
mkdir -p "$project_dir/tls"
cd "$project_dir"

cat > .gitignore <<'EOF'
.env
tls/
EOF

cat > .env.example <<'EOF'
MYSQL_DATABASE=wordpress
MYSQL_USER=wordpress
MYSQL_PASSWORD=replace-me
MYSQL_ROOT_PASSWORD=replace-me-too
EOF

db_password=$(openssl rand -hex 24)
root_password=$(openssl rand -hex 24)
(
    umask 077
    printf '%s\n' 'MYSQL_DATABASE=wordpress' 'MYSQL_USER=wordpress' \
        "MYSQL_PASSWORD=$db_password" "MYSQL_ROOT_PASSWORD=$root_password" > .env
)

openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 365 \
    -subj "/CN=$domain" -addext "subjectAltName=DNS:$domain" \
    -keyout tls/site.key -out tls/site.crt 2>/dev/null

cat > docker-compose.yml <<'EOF'
services:
  db:
    image: mysql:8.0
    environment:
      MYSQL_DATABASE: ${MYSQL_DATABASE}
      MYSQL_USER: ${MYSQL_USER}
      MYSQL_PASSWORD: ${MYSQL_PASSWORD}
      MYSQL_ROOT_PASSWORD: ${MYSQL_ROOT_PASSWORD}
    volumes:
      - dbdata:/var/lib/mysql
    healthcheck:
      test:
        - CMD-SHELL
        - >-
          MYSQL_PWD="$$MYSQL_PASSWORD" mysql --protocol=tcp -h 127.0.0.1
          -u "$$MYSQL_USER" "$$MYSQL_DATABASE" -Nse 'SELECT 1'
      interval: 5s
      timeout: 5s
      retries: 24

  wordpress:
    image: wordpress:php8.3-fpm
    depends_on:
      db:
        condition: service_healthy
    environment:
      WORDPRESS_DB_HOST: db:3306
      WORDPRESS_DB_NAME: ${MYSQL_DATABASE}
      WORDPRESS_DB_USER: ${MYSQL_USER}
      WORDPRESS_DB_PASSWORD: ${MYSQL_PASSWORD}
    volumes:
      - wordpress:/var/www/html

  nginx:
    image: nginx:alpine
    depends_on:
      - wordpress
    ports:
      - "127.0.0.1:80:80"
      - "127.0.0.1:443:443"
    volumes:
      - wordpress:/var/www/html:ro
      - ./nginx.conf:/etc/nginx/conf.d/default.conf:ro
      - ./tls:/etc/nginx/tls:ro

volumes:
  dbdata:
  wordpress:
EOF

cat > nginx.conf <<EOF
server {
    listen 80;
    server_name $domain;
    return 301 https://\$host\$request_uri;
}

server {
    listen 443 ssl;
    server_name $domain;

    ssl_certificate     /etc/nginx/tls/site.crt;
    ssl_certificate_key /etc/nginx/tls/site.key;

    root /var/www/html;
    index index.php;

    location / {
        try_files \$uri \$uri/ /index.php?\$args;
    }

    location ~ \.php\$ {
        try_files \$uri =404;
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_param HTTPS on;
        fastcgi_pass wordpress:9000;
    }

    location ~ /\. {
        deny all;
    }
}
EOF

if ! awk -v name="$domain" '
    $1 == "127.0.0.1" {
        for (i = 2; i <= NF && $i !~ /^#/; i++) {
            if ($i == name) found = 1
        }
    }
    END { exit !found }
' /etc/hosts; then
    printf '127.0.0.1 %s\n' "$domain" | sudo tee -a /etc/hosts >/dev/null
fi

sudo docker compose config --quiet
sudo docker compose up -d
sudo docker compose ps

printf '\n%s\n' 'Перевірка HTTP. Очікується 301 і адреса HTTPS у рядку Location.'
curl --noproxy '*' --silent --show-error --head \
    --retry 8 --retry-connrefused --retry-delay 2 --max-time 5 "http://$domain/"
printf '\n%s\n' 'Перевірка HTTPS. До інсталяції WordPress може відповісти 302.'
curl --noproxy '*' --fail --silent --show-error --head \
    --retry 8 --retry-all-errors --retry-delay 2 --max-time 5 \
    --cacert tls/site.crt "https://$domain/"
printf '\nВідкрий у браузері Ubuntu https://%s/\n' "$domain"
