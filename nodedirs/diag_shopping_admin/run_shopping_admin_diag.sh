#!/bin/bash
# Diagnostic shopping_admin instance — writable pub/static + production mode for JS bundling test.
# Based on run_shopping_admin.sh with three additions:
#   1. pub/static extracted to writable workspace and bind-mounted
#   2. app/etc/env.php extracted, patched to MAGE_MODE=production, and bind-mounted
#   3. After startup: enables JS bundling, deploys adminhtml static content, warms up admin panel

WORKDIR="$(cd "$(dirname "$0")" && pwd)"
cd /scratch3/workspace/vdvo_umass_edu-CS696_S26/webarena_build/shopping_admin/
SIF_FILE="shopping_admin.sif"
INSTANCE_NAME="webarena_shopping_admin"
PORT=7780
WORKSPACE="/tmp/webarena_runtime_shopping_admin"
NODE=$(hostname)

cleanup() {
    echo "Stopping instance and cleaning up local workspace..."
    apptainer instance stop $INSTANCE_NAME 2>/dev/null || true
    rm -rf "$WORKSPACE"
    exit
}
trap cleanup EXIT SIGTERM

echo "=== Diagnostic Shopping Admin (bundling) starting on $NODE at $(date) ==="

apptainer instance stop $INSTANCE_NAME 2>/dev/null || true

for _port in 7780 9000; do
    if ss -tlnp 2>/dev/null | grep -q ":${_port} "; then
        echo "Port $_port in use on $(hostname), requeueing..."
        [[ -n "${SLURM_JOB_ID:-}" ]] && scontrol requeue "$SLURM_JOB_ID"
        exit 0
    fi
done

echo "Wiping and recreating local workspace in $WORKSPACE..."
rm -rf "$WORKSPACE"
mkdir -p "$WORKSPACE/mysql" "$WORKSPACE/esdata" "$WORKSPACE/run/mysqld" \
         "$WORKSPACE/run/nginx" "$WORKSPACE/run/php-fpm" "$WORKSPACE/run/redis" \
         "$WORKSPACE/tmp" "$WORKSPACE/log/mysql" "$WORKSPACE/magento_var" \
         "$WORKSPACE/magento_generated" \
         "$WORKSPACE/pub_static" \
         "$WORKSPACE/magento_etc" \
         "$WORKSPACE/nginx_tmp/tmp/client_body" \
         "$WORKSPACE/nginx_tmp/tmp/proxy" \
         "$WORKSPACE/nginx_tmp/tmp/fastcgi" \
         "$WORKSPACE/nginx_tmp/tmp/uwsgi" \
         "$WORKSPACE/nginx_tmp/tmp/scgi" \
         "$WORKSPACE/nginx_tmp/logs" \
         "$WORKSPACE/log/nginx" \
         "$WORKSPACE/redis" "$WORKSPACE/eslog" "$WORKSPACE/es_config" \
         "$(pwd)/custom_configs"

chmod -R 777 "$WORKSPACE"
touch "$WORKSPACE/run/mysqld/.init"

echo "Extracting pristine data from $SIF_FILE..."
apptainer exec $SIF_FILE cp -a /var/lib/mysql/. "$WORKSPACE/mysql/"
apptainer exec $SIF_FILE cp -a /usr/share/java/elasticsearch/data/. "$WORKSPACE/esdata/" 2>/dev/null || true
apptainer exec $SIF_FILE cp -a /usr/share/java/elasticsearch/config/. "$WORKSPACE/es_config/" 2>/dev/null || true
apptainer exec $SIF_FILE cp -a /var/www/magento2/var/. "$WORKSPACE/magento_var/" 2>/dev/null || true
apptainer exec $SIF_FILE cp -a /var/www/magento2/generated/. "$WORKSPACE/magento_generated/" 2>/dev/null || true
apptainer exec $SIF_FILE cp -a /var/lib/redis/. "$WORKSPACE/redis/" 2>/dev/null || true

echo "Extracting pub/static (writable bind for JS bundle output)..."
apptainer exec $SIF_FILE cp -a /var/www/magento2/pub/static/. "$WORKSPACE/pub_static/"
echo "Extracting app/etc (writable bind for production mode patch)..."
apptainer exec $SIF_FILE cp -a /var/www/magento2/app/etc/. "$WORKSPACE/magento_etc/"

echo "Patching configurations for port $PORT..."
apptainer exec $SIF_FILE cat /etc/nginx/conf.d/default.conf > "$(pwd)/custom_configs/conf_default.conf"
sed -i "s/listen 80/listen $PORT/g" "$(pwd)/custom_configs/conf_default.conf"
sed -i "s/listen \[::\]:80/listen \[::\]:$PORT/g" "$(pwd)/custom_configs/conf_default.conf"

cat > "$(pwd)/custom_configs/start.sh" << 'EOF'
#!/bin/bash
exec supervisord -n -c /etc/supervisord.conf
EOF
chmod +x "$(pwd)/custom_configs/start.sh"

echo "Starting Apptainer instance..."
apptainer instance start \
  --bind "$(pwd)/custom_configs/start.sh:/docker-entrypoint.sh" \
  --bind "$(pwd)/custom_configs/supervisord.conf:/etc/supervisord.conf" \
  --bind "$(pwd)/custom_configs/nginx.conf:/etc/nginx/nginx.conf" \
  --bind "$(pwd)/custom_configs/conf_default.conf:/etc/nginx/conf.d/default.conf" \
  --bind "$(pwd)/custom_configs/mysql.ini:/etc/supervisor.d/mysql.ini" \
  --bind "$WORKSPACE/nginx_tmp:/var/lib/nginx" \
  --bind "$WORKSPACE/mysql:/var/lib/mysql" \
  --bind "$WORKSPACE/redis:/var/lib/redis" \
  --bind "$WORKSPACE/tmp:/tmp" \
  --bind "$WORKSPACE/log:/var/log" \
  --bind "$WORKSPACE/run:/run" \
  --bind "$WORKSPACE/esdata:/usr/share/java/elasticsearch/data" \
  --bind "$WORKSPACE/eslog:/usr/share/java/elasticsearch/logs" \
  --bind "$WORKSPACE/es_config:/usr/share/java/elasticsearch/config" \
  --bind "$WORKSPACE/magento_var:/var/www/magento2/var" \
  --bind "$WORKSPACE/magento_generated:/var/www/magento2/generated" \
  --bind "$WORKSPACE/pub_static:/var/www/magento2/pub/static" \
  --bind "$WORKSPACE/magento_etc:/var/www/magento2/app/etc" \
  $SIF_FILE $INSTANCE_NAME

echo "Launching supervisord..."
apptainer exec instance://$INSTANCE_NAME /docker-entrypoint.sh &
sleep 5

echo "Waiting for MySQL on $NODE..."
for i in $(seq 1 60); do
    if apptainer exec instance://$INSTANCE_NAME \
         mysql -h127.0.0.1 -umagentouser -pMyPassword -e "SELECT 1" magentodb &>/dev/null 2>&1; then
        echo "MySQL ready."
        break
    fi
    [ $i -eq 60 ] && echo "MySQL timeout." && exit 1
    sleep 5
done

echo "Updating Magento base URL to http://$NODE:$PORT/ ..."
apptainer exec instance://$INSTANCE_NAME \
  mysql -h127.0.0.1 -umagentouser -pMyPassword magentodb -e \
  "UPDATE core_config_data SET value='http://$NODE:$PORT/' WHERE path LIKE 'web/%base_url%';"

echo "Flushing Magento cache..."
apptainer exec instance://$INSTANCE_NAME \
  php /var/www/magento2/bin/magento cache:flush

echo "Switching to production mode (required for bundle <script> tag injection)..."
apptainer exec instance://$INSTANCE_NAME \
  php -r "
\$f = '/var/www/magento2/app/etc/env.php';
\$c = include \$f;
\$c['MAGE_MODE'] = 'production';
file_put_contents(\$f, '<?php' . PHP_EOL . 'return ' . var_export(\$c, true) . ';' . PHP_EOL);
echo 'MAGE_MODE set to production.' . PHP_EOL;
" 2>/dev/null

echo "Enabling JS bundling..."
apptainer exec instance://$INSTANCE_NAME \
  php /var/www/magento2/bin/magento config:set dev/js/enable_js_bundling 1
apptainer exec instance://$INSTANCE_NAME \
  php /var/www/magento2/bin/magento config:set dev/js/minify_files 1

echo "Flushing cache before static content deploy..."
apptainer exec instance://$INSTANCE_NAME \
  php /var/www/magento2/bin/magento cache:flush

echo "Deploying adminhtml static content (single-threaded, --jobs 1 required; ~5-15 min)..."
apptainer exec instance://$INSTANCE_NAME \
  php /var/www/magento2/bin/magento setup:static-content:deploy \
    --jobs 1 -f --area adminhtml --theme Magento/backend en_US

echo "Reloading PHP-FPM to pick up new MAGE_MODE..."
apptainer exec instance://$INSTANCE_NAME \
  sh -c 'kill -USR2 $(pgrep -f "php-fpm: master" | head -1) 2>/dev/null || true'
sleep 10

echo "Waiting for Magento storefront HTTP readiness..."
for i in $(seq 1 60); do
    code=$(curl -s -o /dev/null -w "%{http_code}" "http://$NODE:$PORT/" || echo 000)
    if [[ "${code:0:1}" == "2" ]]; then
        echo "Magento storefront ready (code=$code)"
        break
    fi
    echo "Waiting... (HTTP $code)"
    sleep 5
    if [[ $i -eq 60 ]]; then
        echo "Magento HTTP readiness timeout"
        exit 1
    fi
done

echo "Warming up admin panel bundle files (first hit triggers runtime bundle generation)..."
for i in $(seq 1 120); do
    code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 30 "http://$NODE:$PORT/admin/" || echo 000)
    if [[ "${code:0:1}" == "2" || "${code:0:1}" == "3" ]]; then
        echo "Admin panel ready (HTTP $code)"
        break
    fi
    echo "  admin warmup [${i}] HTTP $code"
    sleep 5
    if [[ $i -eq 120 ]]; then
        echo "Admin panel warmup timeout (10 min) — proceeding anyway"
    fi
done

echo "Flushing full_page cache so agents receive HTML with bundle <script> tags..."
apptainer exec instance://$INSTANCE_NAME \
  php /var/www/magento2/bin/magento cache:flush full_page

echo "Verifying bundle tags in admin HTML..."
BUNDLE_COUNT=$(curl -s -L --max-time 30 "http://$NODE:$PORT/admin/" | grep -c "bundle" || true)
echo "Bundle references in /admin/ HTML: $BUNDLE_COUNT"

echo "$NODE" > "${NODEDIR:-$(pwd)/../../homepage}/.shopping_admin_node"

echo "=== Diagnostic Shopping Admin (bundling enabled, production mode) ready ==="
echo "URL: http://$NODE:$PORT"

sleep infinity & wait $!
