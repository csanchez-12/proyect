#!/bin/bash
set -e

BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
DOMAIN="${1,,}"
WEBROOT="$BASE_DIR/certbot/www"
DOMAINS_CONF="$BASE_DIR/nginx/domains.conf"
COMPOSE="$BASE_DIR/docker-compose.deploy.yml"

if [[ ! "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || [[ "$DOMAIN" != *.* ]] || [[ "$DOMAIN" == *..* ]]; then
    echo "Dominio no válido."
    exit 1
fi

echo "Configurando $DOMAIN"

# --- Preflight (un fallo aqui parece "Timeout during connect" de LE) ---
# 1) Webroot y domains.conf deben existir ANTES de levantar el frontend:
#    si no existen, Docker crea un DIRECTORIO en ./certbot/www y en
#    ./nginx/domains.conf, y nginx muere al montar un dir como config.
if [[ -f "$WEBROOT" ]]; then
    echo "Corregido: $WEBROOT era un fichero (Docker lo creo al montar); lo reemplazo por un directorio."
    rm -f "$WEBROOT"
fi
mkdir -p "$WEBROOT/.well-known/acme-challenge"
mkdir -p "$(dirname "$DOMAINS_CONF")"
if [[ -d "$DOMAINS_CONF" ]]; then
    # Docker lo crea vacio si el fichero no existe al crear el contenedor.
    # Se autocura en vez de obligar a correr rmdir+touch a mano.
    if rmdir "$DOMAINS_CONF" 2>/dev/null; then
        echo "Corregido: $DOMAINS_CONF era un directorio vacio creado por Docker."
    else
        echo "ERROR: $DOMAINS_CONF es un directorio NO vacio; revisa su contenido:"
        ls -la "$DOMAINS_CONF"
        exit 1
    fi
fi
touch "$DOMAINS_CONF"

# 2) UFW: abrir 80/443 si esta activo (no toca el Cloud Firewall de DO,
#    eso se abre en panel: Droplet > Networking > Firewalls > 80/443 inbound).
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow 80/tcp
    ufw allow 443/tcp
fi

# 2b) Droplet con Docker+Podman a la vez: Docker deja FORWARD en DROP y
#     Podman asume ACCEPT, asi que los puertos publicados (DNAT a la red
#     podman1) mueren en silencio -> LE ve "Timeout during connect" aunque
#     en local todo responda. Regla de paso permanente (ver unidad systemd
#     podman-forward-fix en el droplet que lo genero).
if command -v iptables >/dev/null 2>&1; then
    for _port in 80 443; do
        iptables -C FORWARD -i eth0 -o podman1 -p tcp --dport "$_port" -j ACCEPT 2>/dev/null \
            || iptables -I FORWARD 1 -i eth0 -o podman1 -p tcp --dport "$_port" -j ACCEPT
    done
fi

# 2c) Droplet con Docker real + UFW + ufw-docker: DOCKER-USER salta a
#     ufw-user-forward y lo que no tiene regla "route allow" muere en
#     ufw-docker-logging-deny (DROP) -> mismo "Timeout" de LE.
if command -v iptables >/dev/null 2>&1 && iptables -L DOCKER-USER >/dev/null 2>&1; then
    for _port in 80 443; do
        iptables -C DOCKER-USER -p tcp --dport "$_port" -j ACCEPT 2>/dev/null \
            || iptables -I DOCKER-USER 1 -p tcp --dport "$_port" -j ACCEPT
    done
fi

# 3) El frontend tiene que estar arriba y escuchando ANTES de certbot:
#    el default_server de nginx.conf ya sirve /.well-known/acme-challenge/.
#    --force-recreate es imprescindible si el contenedor ya existia: conserva
#    el mount al directorio/inode borrado de domains.conf (nginx ve un
#    directorio donde espera un fichero -> "[emerg] ... is a directory" y
#    muere en bucle) y un `up -d` a secas lo arranca sin recrearlo.
#    --build usa el frontend/nginx.conf generico del repo; sin el, la imagen
#    vieja de GHCR trae el server hardcodeado de otro dominio cuyo
#    certificado no existe en este droplet y nginx tampoco arranca.
if grep -Fq "frontend/nginx.conf:/etc/nginx/conf.d/default.conf" "$COMPOSE"; then
    # El compose monta el nginx.conf del host sobre el de la imagen: no hace
    # falta recompilar (en un droplet de 1GB el build de vite puede OOM),
    # el conf corregido del host es el que manda.
    docker compose -f "$COMPOSE" up -d --force-recreate frontend
elif [[ -f "$BASE_DIR/frontend/Dockerfile" ]]; then
    # Sin mount: la imagen de GHCR puede traer el default.conf roto,
    # recompilar desde el frontend/nginx.conf del host lo corrige.
    docker compose -f "$COMPOSE" up -d --build --force-recreate frontend
else
    docker compose -f "$COMPOSE" pull frontend || true
    docker compose -f "$COMPOSE" up -d --force-recreate frontend
fi
for _ in $(seq 1 15); do
    if curl -fs --max-time 3 http://127.0.0.1/health >/dev/null 2>&1; then break; fi
    sleep 2
done
if ! curl -fs --max-time 3 http://127.0.0.1/health >/dev/null 2>&1; then
    echo "ERROR: el frontend no responde en http://127.0.0.1/health"
    echo "--- docker compose ps frontend ---"
    docker compose -f "$COMPOSE" ps frontend || true
    echo "--- docker compose logs frontend --tail=50 ---"
    docker compose -f "$COMPOSE" logs --tail=50 frontend || true
    exit 1
fi

# 4) Autoprueba del challenge (local OK + externo timeout = firewall DO/UFW).
echo "probe-ok" > "$WEBROOT/.well-known/acme-challenge/probe"
curl -fs "http://127.0.0.1/.well-known/acme-challenge/probe" >/dev/null \
    || { echo "ERROR: nginx no sirve el webroot en local. Revisa el mount :$WEBROOT:/var/www/certbot:ro"; exit 1; }
if ! curl -fs --max-time 8 "http://$DOMAIN/.well-known/acme-challenge/probe" >/dev/null 2>&1; then
    echo "ADVERTENCIA: $DOMAIN no es alcanzable desde fuera por el :80."
    echo "  - DNS A debe apuntar a la IP publica de este droplet (dig +short A $DOMAIN)."
    echo "  - Abre TCP 80/443 en el Cloud Firewall de DigitalOcean si esta adjunto a este droplet."
    echo "  - En local si responde (127.0.0.1/health OK) pero fuera no: es el firewall, no certbot."
fi
rm -f "$WEBROOT/.well-known/acme-challenge/probe"

if [[ ! -f "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" ]]; then
    if ! command -v certbot >/dev/null 2>&1; then
        echo "certbot no encontrado; instalando..."
        apt-get update -qq && apt-get install -y -qq certbot
    fi

    read -rp "Correo para Let's Encrypt: " EMAIL

    certbot certonly \
        --webroot -w "$WEBROOT" \
        -d "$DOMAIN" \
        --cert-name "$DOMAIN" \
        --email "$EMAIL" \
        --agree-tos \
        --non-interactive \
        --keep-until-expiring
else
    echo "Ya existe un certificado para $DOMAIN"
fi

if ! grep -Fq "server_name $DOMAIN;" "$DOMAINS_CONF"; then
cat >> "$DOMAINS_CONF" <<NGINX

# Dominio: $DOMAIN
server {
    listen 80;
    server_name $DOMAIN;

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/certbot;
        try_files \$uri =404;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
    listen 443 ssl;
    server_name $DOMAIN;

    ssl_certificate /etc/letsencrypt/live/$DOMAIN/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$DOMAIN/privkey.pem;

    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:SSL:10m;

    root /usr/share/nginx/html;
    index index.html;

    location /api/news/events/ {
        proxy_pass http://backend:3000/news/events/;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header Connection "";
        proxy_buffering off;
        proxy_cache off;
        proxy_read_timeout 1h;
        proxy_send_timeout 1h;
    }

    location /api/ {
        proxy_pass http://backend:3000/;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }

    location = /health {
        access_log off;
        default_type text/plain;
        return 200 "healthy";
    }

    location /assets/ {
        expires 1y;
        add_header Cache-Control "public, immutable";
    }

    location = /index.html {
        add_header Cache-Control "no-cache";
        # OG dinamico: nginx reemplaza el placeholder por el dominio de este
        # bloque al servir el HTML, asi WhatsApp/Facebook ven la URL absoluta
        # correcta (og:url / og:image) sin recompilar por dominio.
        # "tudominio.com" cubre imagenes ya compiladas con ese placeholder.
        sub_filter_once off;
        sub_filter "tudominio.com" "$DOMAIN";
        sub_filter "__DOMAIN__" "$DOMAIN";
    }

    location / {
        try_files \$uri \$uri/ /index.html;
    }
}
NGINX
else
    echo "El dominio ya está registrado en Nginx."
    # Bloques generados antes del OG dinamico: insertar el sub_filter en el
    # location = /index.html de ESTE dominio, sin tocar los demas bloques.
    if ! grep -Fq "sub_filter \"tudominio.com\" \"$DOMAIN\";" "$DOMAINS_CONF"; then
        echo "Actualizando bloque existente: sub_filter para og:url/og:image..."
        awk -v dom="$DOMAIN" '
            /^# Dominio:/ { active = ($0 ~ dom) }
            active && !done && /location = \/index\.html \{/ {
                print
                print "        sub_filter_once off;"
                print "        sub_filter \"tudominio.com\" \"" dom "\";"
                print "        sub_filter \"__DOMAIN__\" \"" dom "\";"
                done = 1
                next
            }
            { print }
        ' "$DOMAINS_CONF" > "$DOMAINS_CONF.tmp" && mv "$DOMAINS_CONF.tmp" "$DOMAINS_CONF"
    fi
fi

docker compose -f "$COMPOSE" exec -T frontend nginx -t
docker compose -f "$COMPOSE" exec -T frontend nginx -s reload

echo "Dominio $DOMAIN configurado correctamente."