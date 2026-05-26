#!/bin/bash
# Diagnostic shopping instance — writable pub/static + production mode for JS bundling test.
# Based on run_shopping.sh with three additions:
#   1. pub/static extracted to writable workspace and bind-mounted
#   2. app/etc/env.php extracted, patched to MAGE_MODE=production, and bind-mounted
#   3. After startup: enables JS bundling, deploys static content, warms up bundle files

cd /scratch3/workspace/vdvo_umass_edu-CS696_S26/webarena_build/shopping/
SIF_FILE="shopping.sif"
INSTANCE_NAME="webarena_shopping"
PORT=7770
WORKSPACE="/tmp/webarena_runtime_shopping"
NODE=$(hostname)

cleanup() {
    echo "Stopping instance and cleaning up local workspace..."
    apptainer instance stop $INSTANCE_NAME 2>/dev/null || true
    rm -rf "$WORKSPACE"
    exit
}
trap cleanup EXIT SIGTERM

echo "Initializing fresh environment in $WORKSPACE..."
apptainer instance stop $INSTANCE_NAME 2>/dev/null || true

for _port in 7770 9000; do
    if ss -tlnp 2>/dev/null | grep -q ":${_port} "; then
        echo "Port $_port in use on $(hostname), requeueing..."
        [[ -n "${SLURM_JOB_ID:-}" ]] && scontrol requeue "$SLURM_JOB_ID"
        exit 0
    fi
done

rm -rf "$WORKSPACE"
mkdir -p "$WORKSPACE/mysql" "$WORKSPACE/esdata" "$WORKSPACE/eslog" "$WORKSPACE/run/mysqld" \
         "$WORKSPACE/run/nginx" "$WORKSPACE/run/php-fpm" "$WORKSPACE/tmp" \
         "$WORKSPACE/log/mysql" "$WORKSPACE/log/nginx" \
         "$WORKSPACE/magento_var" "$WORKSPACE/magento_generated" \
         "$WORKSPACE/pub_static" \
         "$WORKSPACE/magento_etc" \
         "$WORKSPACE/nginx_tmp/tmp/client_body" \
         "$WORKSPACE/nginx_tmp/tmp/proxy" \
         "$WORKSPACE/nginx_tmp/tmp/fastcgi" \
         "$WORKSPACE/nginx_tmp/tmp/uwsgi" \
         "$WORKSPACE/nginx_tmp/tmp/scgi" \
         "$WORKSPACE/nginx_tmp/logs" \
         "$(pwd)/custom_configs"

chmod -R 777 "$WORKSPACE"
touch "$WORKSPACE/run/mysqld/.init"

echo "Extracting fresh state from $SIF_FILE..."
apptainer exec $SIF_FILE cp -a /var/lib/mysql/. "$WORKSPACE/mysql/"
apptainer exec $SIF_FILE cp -a /usr/share/java/elasticsearch/data/. "$WORKSPACE/esdata/" 2>/dev/null || true
apptainer exec $SIF_FILE cp -a /var/www/magento2/var/. "$WORKSPACE/magento_var/" 2>/dev/null || true
echo "Extracting pub/static from SIF (writable bind for bundling)..."
apptainer exec $SIF_FILE cp -a /var/www/magento2/pub/static/. "$WORKSPACE/pub_static/"

echo "Extracting app/etc (writable bind so we can set production mode)..."
apptainer exec $SIF_FILE cp -a /var/www/magento2/app/etc/. "$WORKSPACE/magento_etc/"

echo "Generating custom configs for port $PORT..."
apptainer exec $SIF_FILE cat /etc/nginx/conf.d/default.conf > $(pwd)/custom_configs/conf_default.conf
apptainer exec $SIF_FILE cat /etc/nginx/http.d/default.conf > $(pwd)/custom_configs/http_default.conf

sed -i "s/listen 80/listen $PORT/g" $(pwd)/custom_configs/conf_default.conf
sed -i "s/listen \[::\]:80/listen \[::\]:7770/g" $(pwd)/custom_configs/conf_default.conf
sed -i "s/listen 80/listen $PORT/g" $(pwd)/custom_configs/http_default.conf
sed -i "s/listen \[::\]:80/listen \[::\]:7770/g" $(pwd)/custom_configs/http_default.conf

echo "Starting Apptainer instance with writable pub/static and production env.php..."
apptainer instance run \
  --bind $(pwd)/custom_configs/conf_default.conf:/etc/nginx/conf.d/default.conf \
  --bind $(pwd)/custom_configs/http_default.conf:/etc/nginx/http.d/default.conf \
  --bind $(pwd)/custom_configs/elasticsearch.ini:/etc/supervisor.d/elasticsearch.ini \
  --bind $(pwd)/custom_configs/mysql.ini:/etc/supervisor.d/mysql.ini \
  --bind "$WORKSPACE/mysql:/var/lib/mysql" \
  --bind "$WORKSPACE/esdata:/usr/share/java/elasticsearch/data" \
  --bind "$WORKSPACE/eslog:/usr/share/java/elasticsearch/logs" \
  --bind "$WORKSPACE/run:/var/run" \
  --bind "$WORKSPACE/tmp:/tmp" \
  --bind "$WORKSPACE/log:/var/log" \
  --bind "$WORKSPACE/nginx_tmp:/var/lib/nginx" \
  --bind "$WORKSPACE/magento_var:/var/www/magento2/var" \
  --bind "$WORKSPACE/magento_generated:/var/www/magento2/generated" \
  --bind "$WORKSPACE/pub_static:/var/www/magento2/pub/static" \
  --bind "$WORKSPACE/magento_etc:/var/www/magento2/app/etc" \
  --env "ES_JAVA_OPTS=-Xms512m -Xmx512m" \
  $SIF_FILE $INSTANCE_NAME

echo "Waiting for MySQL on $NODE..."
for i in $(seq 1 60); do
    if apptainer exec instance://$INSTANCE_NAME \
         mysql -h127.0.0.1 -umagentouser -pMyPassword -e "SELECT 1" magentodb &>/dev/null 2>&1; then
        echo "MySQL is ready."
        break
    fi
    [ $i -eq 60 ] && echo "MySQL failed to start." && exit 1
    sleep 5
done

echo "Updating Magento base URL to http://$NODE:$PORT/ ..."
apptainer exec instance://$INSTANCE_NAME \
  mysql -h127.0.0.1 -umagentouser -pMyPassword magentodb -e \
  "UPDATE core_config_data SET value='http://$NODE:$PORT/' WHERE path LIKE 'web/%base_url%';"

echo "Switching Magento to production mode (required for bundle <script> tag injection)..."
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

echo "Flushing Magento cache before deploy..."
apptainer exec instance://$INSTANCE_NAME \
  php /var/www/magento2/bin/magento cache:flush

echo "Deploying static content (single-threaded, frontend only, Magento/luma en_US)..."
echo "This takes ~5-15 minutes..."
apptainer exec instance://$INSTANCE_NAME \
  php /var/www/magento2/bin/magento setup:static-content:deploy \
    --jobs 1 \
    -f \
    --area frontend \
    --theme Magento/luma \
    en_US

echo "Flushing Magento cache and reloading PHP-FPM to pick up production MAGE_MODE..."
apptainer exec instance://$INSTANCE_NAME \
  php /var/www/magento2/bin/magento cache:flush
apptainer exec instance://$INSTANCE_NAME \
  sh -c 'kill -USR2 $(pgrep -f "php-fpm: master" | head -1) 2>/dev/null && echo "PHP-FPM reloaded" || true'
sleep 5

echo "Warming up bundle files (loading pages so Magento generates js/bundle/*.min.js)..."
# Wait briefly for nginx/php-fpm to be ready after cache flush
sleep 10
curl -s -L "http://$NODE:$PORT/" > /dev/null
curl -s -L "http://$NODE:$PORT/catalog/category/view/id/3" > /dev/null
curl -s -L "http://$NODE:$PORT/catalogsearch/result/?q=shirt" > /dev/null
echo "Warm-up done. Flushing full_page cache so next request gets bundle <script> tags..."
apptainer exec instance://$INSTANCE_NAME \
  php /var/www/magento2/bin/magento cache:flush full_page

echo "$NODE" > "${NODEDIR:-$(pwd)/../homepage}/.shopping_node"

echo "=== Diagnostic Shopping (bundling enabled, production mode) ready ==="
echo "URL: http://$NODE:$PORT"

sleep infinity & wait $!
