#!/bin/bash
# run_gitlab_diag.sh — Profile GitLab page latency to identify bottlenecks.
#
# Measures TTFB (server-side processing time) and total load time across three rounds:
#   Round 1 — Cold:          immediately after startup (cold PostgreSQL cache, cold Redis)
#   Round 2 — Post-VACUUM:   after VACUUM ANALYZE updates query planner statistics
#   Round 3 — Post-warmup:   after hitting each page 3× to populate Redis view cache
#
# Also measures memory freed by disabling 5 monitoring services
# (alertmanager, prometheus, gitlab-exporter, postgres-exporter, redis-exporter).
#
# Pages profiled — chosen to cover the main WebArena task types:
#   /users/sign_in                                    baseline Rails render, no auth/git
#   /explore/repos                                    public repo browser, DB query only
#   /a11yproject/a11yproject.com                      most common repo (11 tasks start here)
#   /                                                 user dashboard (authenticated)
#   /a11yproject/a11yproject.com/-/commits/master     commits listing — Gitaly-heavy
#   /a11yproject/a11yproject.com/-/issues             issue listing — DB-heavy
#   /api/v4/projects (JSON)                           pure Rails JSON, no view rendering
#
# Run as a SLURM job or directly on a node that has webarena_build checked out.
# Output goes to stdout (captured by SLURM log).

WORKDIR="$(cd "$(dirname "$0")/../../gitlab" && pwd)"
cd "$WORKDIR"

SIF_FILE="gitlab.sif"
INSTANCE_NAME="webarena_gitlab_diag"
PORT=8023
WORKSPACE="/tmp/webarena_runtime_gitlab_diag"
NODE=$(hostname)
COOKIE_JAR="/tmp/gl_diag_cookies.txt"
RESP_FILE="/tmp/gl_diag_resp.html"

cleanup() {
    echo ""
    echo "=== Stopping instance and cleaning up ==="
    apptainer instance stop $INSTANCE_NAME 2>/dev/null || true
    rm -rf "$WORKSPACE" "$COOKIE_JAR" "$RESP_FILE"
    exit
}
trap cleanup EXIT SIGTERM

echo "=== GitLab Diagnostic starting on $NODE at $(date) ==="

########################################
# 1. Bootstrap (same as run_gitlab.sh)
########################################

apptainer instance stop $INSTANCE_NAME 2>/dev/null || true

for _port in $PORT; do
    if ss -tlnp 2>/dev/null | grep -q ":${_port} "; then
        echo "Port $_port already in use on $NODE — is another GitLab running?"
        exit 1
    fi
done

echo "Wiping and recreating workspace at $WORKSPACE..."
rm -rf "$WORKSPACE"
mkdir -p "$WORKSPACE/gitlab_data" "$WORKSPACE/etc_gitlab" "$WORKSPACE/log_gitlab" \
         "$WORKSPACE/run" "$WORKSPACE/tmp"

echo "Extracting pristine data from SIF (this takes ~1-2 minutes)..."
apptainer exec $SIF_FILE cp -a /var/opt/gitlab/. "$WORKSPACE/gitlab_data/"
apptainer exec $SIF_FILE cp -a /etc/gitlab/.    "$WORKSPACE/etc_gitlab/"
apptainer exec $SIF_FILE cp -a /var/log/gitlab/. "$WORKSPACE/log_gitlab/"

if [ -d "$WORKSPACE/gitlab_data/postgresql/data" ]; then
    chmod 700 "$WORKSPACE/gitlab_data/postgresql/data"
fi
echo "gitlab  $USER  gitlab" >> "$WORKSPACE/gitlab_data/postgresql/data/pg_ident.conf"
chmod -R 777 "$WORKSPACE/run" "$WORKSPACE/tmp" "$WORKSPACE/log_gitlab"

sed -i "s|external_url .*|external_url 'http://$NODE:$PORT'|g" "$WORKSPACE/etc_gitlab/gitlab.rb"

echo "Starting Apptainer instance..."
SV="$WORKDIR/custom_configs/sv_run"
apptainer instance start \
  --writable-tmpfs \
  --bind "$WORKSPACE/gitlab_data:/var/opt/gitlab" \
  --bind "$WORKSPACE/etc_gitlab:/etc/gitlab" \
  --bind "$WORKSPACE/log_gitlab:/var/log/gitlab" \
  --bind "$WORKSPACE/run:/run" \
  --bind "$WORKSPACE/tmp:/tmp" \
  --bind "$SV/alertmanager:/opt/gitlab/sv/alertmanager/run" \
  --bind "$SV/gitaly:/opt/gitlab/sv/gitaly/run" \
  --bind "$SV/gitlab-exporter:/opt/gitlab/sv/gitlab-exporter/run" \
  --bind "$SV/gitlab-kas:/opt/gitlab/sv/gitlab-kas/run" \
  --bind "$SV/gitlab-workhorse:/opt/gitlab/sv/gitlab-workhorse/run" \
  --bind "$SV/postgres-exporter:/opt/gitlab/sv/postgres-exporter/run" \
  --bind "$SV/postgresql:/opt/gitlab/sv/postgresql/run" \
  --bind "$SV/prometheus:/opt/gitlab/sv/prometheus/run" \
  --bind "$SV/puma:/opt/gitlab/sv/puma/run" \
  --bind "$SV/redis:/opt/gitlab/sv/redis/run" \
  --bind "$SV/redis-exporter:/opt/gitlab/sv/redis-exporter/run" \
  --bind "$SV/sidekiq:/opt/gitlab/sv/sidekiq/run" \
  $SIF_FILE $INSTANCE_NAME

echo "Launching Omnibus services via runsvdir..."
apptainer exec instance://$INSTANCE_NAME \
  /opt/gitlab/embedded/bin/runsvdir -P /opt/gitlab/service &

echo "Waiting for GitLab health check on http://$NODE:$PORT ..."
for i in $(seq 1 60); do
    CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 \
        "http://localhost:$PORT/-/health" 2>/dev/null || echo "000")
    if [ "$CODE" = "200" ]; then
        echo "GitLab healthy (HTTP 200) after $((i * 10))s"
        break
    fi
    [ $i -eq 60 ] && echo "ERROR: GitLab not healthy after 600s" && exit 1
    echo "  Attempt $i/60: HTTP $CODE, waiting 10s..."
    sleep 10
done

echo "Resetting root password..."
GITLAB_ROOT_HASH=$(apptainer exec instance://$INSTANCE_NAME \
    /opt/gitlab/embedded/bin/ruby \
    -e "require 'bcrypt'; puts BCrypt::Password.create('webarena1234!', cost: 10)" 2>/dev/null)
apptainer exec instance://$INSTANCE_NAME \
    /opt/gitlab/embedded/bin/psql \
    -h /var/opt/gitlab/postgresql -U gitlab -d gitlabhq_production \
    -c "UPDATE users SET encrypted_password='${GITLAB_ROOT_HASH}', password_automatically_set=false, reset_password_token=NULL, reset_password_sent_at=NULL WHERE username='root';" \
    > /dev/null 2>&1

echo "Root password reset to 'webarena1234!'"
echo "GitLab is up. Starting diagnostic measurements."
echo ""

########################################
# 2. Auth: get session cookie via curl login
########################################

setup_auth() {
    rm -f "$COOKIE_JAR"
    # GET login page to get CSRF token
    CSRF=$(curl -sc "$COOKIE_JAR" -s "http://localhost:$PORT/users/sign_in" \
        | grep -o 'name="authenticity_token" value="[^"]*"' \
        | head -1 | grep -o 'value="[^"]*"' | cut -d'"' -f2)
    if [ -z "$CSRF" ]; then
        echo "WARNING: could not extract CSRF token — authenticated pages will show login redirects"
        return 1
    fi
    HTTP_STATUS=$(curl -sb "$COOKIE_JAR" -c "$COOKIE_JAR" -s \
        -d "user[login]=root&user[password]=webarena1234!&authenticity_token=${CSRF}" \
        -X POST "http://localhost:$PORT/users/sign_in" \
        -L -o "$RESP_FILE" -w "%{http_code}" 2>/dev/null)
    if grep -q 'data-testid="user-menu"\|You are already signed in\|/-/profile' "$RESP_FILE" 2>/dev/null; then
        echo "Auth: logged in as root (HTTP $HTTP_STATUS)"
    else
        echo "WARNING: login may have failed (HTTP $HTTP_STATUS) — check RESP_FILE for details"
    fi
}

########################################
# 3. Measurement function
########################################

# measure_page LABEL URL [--no-auth]
# Prints one line:  LABEL  TTFB=Xs  Total=Xs  HTTP=NNN  JS=N  CSS=N  bytes=N
measure_page() {
    local label="$1"
    local url="$2"
    local no_auth="${3:-}"

    local curl_auth_flag="-b $COOKIE_JAR"
    [ -n "$no_auth" ] && curl_auth_flag=""

    # Measure TTFB and total, save body
    read ttfb total http_code bytes < <(
        curl -s $curl_auth_flag -L \
            -o "$RESP_FILE" \
            -w "%{time_starttransfer} %{time_total} %{http_code} %{size_download}" \
            --max-time 90 \
            "http://localhost:$PORT${url}" 2>/dev/null || echo "ERR ERR ERR 0"
    )

    # Count JS and CSS tags in response HTML
    local js_count=0 css_count=0
    if [ -f "$RESP_FILE" ]; then
        js_count=$(grep -oiE 'src="[^"]+\.js(\?[^"]*)?"' "$RESP_FILE" 2>/dev/null | wc -l)
        css_count=$(grep -oiE 'href="[^"]+\.css(\?[^"]*)?"' "$RESP_FILE" 2>/dev/null | wc -l)
    fi

    printf "  %-50s  TTFB=%6.2fs  Total=%6.2fs  HTTP=%-3s  JS=%-3d  CSS=%-3d  bytes=%-7s\n" \
        "$label" "$ttfb" "$total" "$http_code" "$js_count" "$css_count" "$bytes"
}

run_all_pages() {
    measure_page "/users/sign_in      (no-auth baseline)" "/users/sign_in"            --no-auth
    measure_page "/explore/repos      (no-auth, DB-only)"  "/explore/repos"           --no-auth
    measure_page "/a11yproject/a11y   (no-auth, repo home)" "/a11yproject/a11yproject.com"  --no-auth
    measure_page "/                   (authed dashboard)"   "/"
    measure_page "/a11y/-/commits     (authed, Gitaly-heavy)" "/a11yproject/a11yproject.com/-/commits/master"
    measure_page "/a11y/-/issues      (authed, DB-heavy)"   "/a11yproject/a11yproject.com/-/issues"
    measure_page "/api/v4/projects    (JSON, no view render)" "/api/v4/projects?private_token=SKIP&per_page=5" --no-auth
}

########################################
# 4. Memory snapshot helper
########################################

print_top_procs() {
    echo "  Top processes by RSS inside container:"
    apptainer exec instance://$INSTANCE_NAME \
        ps aux --sort=-%mem --no-headers 2>/dev/null \
        | awk '{printf "    %-20s  RSS=%sMB\n", $11, int($6/1024)}' \
        | head -12
    local total_kb
    total_kb=$(apptainer exec instance://$INSTANCE_NAME \
        ps aux --no-headers 2>/dev/null | awk '{sum+=$6} END {print sum}')
    echo "  Total RSS (all container procs): $((total_kb / 1024)) MB"
}

########################################
# 5. API token for /api/v4 calls (replace SKIP placeholder)
########################################

# Create a PAT via psql — insert a plaintext token (GitLab 14.x+ stores token_digest,
# so we use gitlab-rails runner for a valid token.  If runner is too slow, API calls
# will return 401 which is clearly visible in the HTTP column.
echo "Creating personal access token for API measurements..."
API_TOKEN=$(apptainer exec instance://$INSTANCE_NAME \
    /opt/gitlab/bin/gitlab-rails runner \
    "t = User.find_by_username('root').personal_access_tokens.create!(name:'diag', scopes:['api']); puts t.token" \
    2>/dev/null | tail -1)
if [ -n "$API_TOKEN" ] && [ ${#API_TOKEN} -gt 10 ]; then
    echo "API token created: ${API_TOKEN:0:8}..."
    API_SUFFIX="?private_token=${API_TOKEN}&per_page=5"
else
    echo "WARNING: Could not create API token (runner may be slow) — API row will show 401"
    API_SUFFIX="?per_page=5"
fi

# Patch the measure_page call for /api/v4 to use the real token
measure_api() {
    local ttfb total http_code bytes
    read ttfb total http_code bytes < <(
        curl -s -L -o "$RESP_FILE" \
            -w "%{time_starttransfer} %{time_total} %{http_code} %{size_download}" \
            --max-time 30 \
            "http://localhost:${PORT}/api/v4/projects${API_SUFFIX}" 2>/dev/null \
            || echo "ERR ERR ERR 0"
    )
    printf "  %-50s  TTFB=%6.2fs  Total=%6.2fs  HTTP=%-3s  JS=%-3d  CSS=%-3d  bytes=%-7s\n" \
        "/api/v4/projects    (JSON, no view render)" \
        "$ttfb" "$total" "$http_code" 0 0 "$bytes"
}

########################################
# 6. Round 1 — Cold (no cache)
########################################

setup_auth

echo "============================================================"
echo "ROUND 1: Cold (fresh startup, no cache warming)"
echo "============================================================"
print_top_procs
echo ""
measure_page "/users/sign_in      (no-auth baseline)"       "/users/sign_in"                              --no-auth
measure_page "/explore/repos      (no-auth, DB-only)"        "/explore/repos"                              --no-auth
measure_page "/a11yproject        (no-auth, repo home)"      "/a11yproject/a11yproject.com"                --no-auth
measure_page "/                   (authed dashboard)"        "/"
measure_page "/a11y/-/commits     (authed, Gitaly-heavy)"    "/a11yproject/a11yproject.com/-/commits/master"
measure_page "/a11y/-/issues      (authed, DB-heavy)"        "/a11yproject/a11yproject.com/-/issues"
measure_api
echo ""

########################################
# 7. Round 2 — After PostgreSQL VACUUM ANALYZE
########################################

echo "Running VACUUM ANALYZE on gitlabhq_production..."
VACUUM_START=$(date +%s)
apptainer exec instance://$INSTANCE_NAME \
    /opt/gitlab/embedded/bin/psql \
    -h /var/opt/gitlab/postgresql -U gitlab -d gitlabhq_production \
    -c "VACUUM ANALYZE;" > /dev/null 2>&1
VACUUM_END=$(date +%s)
echo "VACUUM ANALYZE complete in $((VACUUM_END - VACUUM_START))s"
echo ""

setup_auth

echo "============================================================"
echo "ROUND 2: Post-VACUUM ANALYZE"
echo "============================================================"
measure_page "/users/sign_in      (no-auth baseline)"       "/users/sign_in"                              --no-auth
measure_page "/explore/repos      (no-auth, DB-only)"        "/explore/repos"                              --no-auth
measure_page "/a11yproject        (no-auth, repo home)"      "/a11yproject/a11yproject.com"                --no-auth
measure_page "/                   (authed dashboard)"        "/"
measure_page "/a11y/-/commits     (authed, Gitaly-heavy)"    "/a11yproject/a11yproject.com/-/commits/master"
measure_page "/a11y/-/issues      (authed, DB-heavy)"        "/a11yproject/a11yproject.com/-/issues"
measure_api
echo ""

########################################
# 8. Round 3 — After cache warm-up
########################################

echo "Warming up: hitting each page 3 times to populate Redis view cache..."
WARMUP_PAGES=(
    "/"
    "/users/sign_in"
    "/explore/repos"
    "/a11yproject/a11yproject.com"
    "/a11yproject/a11yproject.com/-/commits/master"
    "/a11yproject/a11yproject.com/-/issues"
    "/a11yproject/a11yproject.com/-/merge_requests"
    "/primer/design"
    "/primer/design/-/commits/master"
    "/primer/design/-/issues"
)
for page in "${WARMUP_PAGES[@]}"; do
    for rep in 1 2 3; do
        curl -s -b "$COOKIE_JAR" -L -o /dev/null \
            --max-time 60 "http://localhost:${PORT}${page}" 2>/dev/null
    done
    echo "  warmed: $page"
done
echo "Warm-up complete."
echo ""

setup_auth

echo "============================================================"
echo "ROUND 3: Post-warmup (Redis view cache populated)"
echo "============================================================"
measure_page "/users/sign_in      (no-auth baseline)"       "/users/sign_in"                              --no-auth
measure_page "/explore/repos      (no-auth, DB-only)"        "/explore/repos"                              --no-auth
measure_page "/a11yproject        (no-auth, repo home)"      "/a11yproject/a11yproject.com"                --no-auth
measure_page "/                   (authed dashboard)"        "/"
measure_page "/a11y/-/commits     (authed, Gitaly-heavy)"    "/a11yproject/a11yproject.com/-/commits/master"
measure_page "/a11y/-/issues      (authed, DB-heavy)"        "/a11yproject/a11yproject.com/-/issues"
measure_api
echo ""

########################################
# 9. Memory: baseline vs. monitoring services disabled
########################################

echo "============================================================"
echo "MEMORY ANALYSIS: before vs. after disabling monitoring services"
echo "============================================================"
echo "--- Before (all services running) ---"
print_top_procs
echo ""

echo "Stopping monitoring services: alertmanager, prometheus, gitlab-exporter,"
echo "  postgres-exporter, redis-exporter, gitlab-kas..."
for svc in alertmanager prometheus gitlab-exporter postgres-exporter redis-exporter gitlab-kas; do
    apptainer exec instance://$INSTANCE_NAME \
        /opt/gitlab/embedded/bin/sv stop "/opt/gitlab/service/${svc}" 2>/dev/null \
        && echo "  stopped: $svc" \
        || echo "  skip (not running or already stopped): $svc"
done

sleep 5
echo ""
echo "--- After (monitoring services stopped) ---"
print_top_procs
echo ""

########################################
# 10. Round 4 — After disabling monitoring services
########################################

echo "============================================================"
echo "ROUND 4: After disabling monitoring services"
echo "============================================================"
measure_page "/users/sign_in      (no-auth baseline)"       "/users/sign_in"                              --no-auth
measure_page "/a11yproject        (no-auth, repo home)"      "/a11yproject/a11yproject.com"                --no-auth
measure_page "/                   (authed dashboard)"        "/"
measure_page "/a11y/-/commits     (authed, Gitaly-heavy)"    "/a11yproject/a11yproject.com/-/commits/master"
measure_page "/a11y/-/issues      (authed, DB-heavy)"        "/a11yproject/a11yproject.com/-/issues"
measure_api
echo ""

########################################
# 11. Done — keep alive for manual inspection
########################################

echo "============================================================"
echo "DIAGNOSTIC COMPLETE at $(date)"
echo "GitLab still running at http://$NODE:$PORT"
echo "Root credentials: root / webarena1234!"
echo "SSH tunnel: ssh -L $PORT:$NODE:$PORT <user>@unity.rc.umass.edu"
echo "Press Ctrl-C or scancel to stop."
echo "============================================================"

sleep infinity & wait $!
