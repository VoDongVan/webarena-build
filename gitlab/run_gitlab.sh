#!/bin/bash
# run_gitlab.sh — Start a fresh WebArena GitLab instance.

# --- Configuration ---
WORKDIR="$(cd "$(dirname "$0")" && pwd)"
cd "$WORKDIR"
SIF_FILE="gitlab.sif"
INSTANCE_NAME="webarena_gitlab"
PORT=8023

# Local workspace on the node's SSD
WORKSPACE="/tmp/webarena_runtime_gitlab"
NODE=$(hostname)

# --- Cleanup Function ---
cleanup() {
    echo "Stopping instance and cleaning up local workspace..."
    apptainer instance stop $INSTANCE_NAME 2>/dev/null || true
    rm -rf "$WORKSPACE"
    exit
}
trap cleanup EXIT SIGTERM

echo "=== GitLab starting on $NODE at $(date) ==="

# --- 1. Fresh Start: Environment Prep ---
apptainer instance stop $INSTANCE_NAME 2>/dev/null || true

# --- Pre-flight port check: requeue if needed ports are already in use ---
for _port in 8023; do
    if ss -tlnp 2>/dev/null | grep -q ":${_port} "; then
        echo "Port $_port in use on $(hostname), requeueing..."
        [[ -n "${SLURM_JOB_ID:-}" ]] && scontrol requeue "$SLURM_JOB_ID"
        exit 0
    fi
done

echo "Wiping and recreating local workspace in $WORKSPACE..."
rm -rf "$WORKSPACE"
mkdir -p "$WORKSPACE/gitlab_data" "$WORKSPACE/etc_gitlab" "$WORKSPACE/log_gitlab" \
         "$WORKSPACE/run" "$WORKSPACE/tmp"

# --- 2. Force Extraction from SIF (The "Fresh" Data) ---
# GitLab's data is large; this may take a minute.
echo "Extracting pristine data from $SIF_FILE to local SSD..."

# /var/opt/gitlab (Postgres, Redis, Repositories)
apptainer exec $SIF_FILE cp -a /var/opt/gitlab/. "$WORKSPACE/gitlab_data/"
# /etc/gitlab (Configurations)
apptainer exec $SIF_FILE cp -a /etc/gitlab/. "$WORKSPACE/etc_gitlab/"
# /var/log/gitlab (Logs)
apptainer exec $SIF_FILE cp -a /var/log/gitlab/. "$WORKSPACE/log_gitlab/"

# Fix PostgreSQL permissions immediately after extraction
if [ -d "$WORKSPACE/gitlab_data/postgresql/data" ]; then
    chmod 700 "$WORKSPACE/gitlab_data/postgresql/data"
fi

# Patch pg_ident.conf: map the HPC user to the 'gitlab' PostgreSQL user.
# The SIF's pg_ident.conf only maps 'git' -> 'gitlab'; since we run as
# $USER (not 'git'), peer auth fails without this line.
echo "gitlab  $USER  gitlab" >> "$WORKSPACE/gitlab_data/postgresql/data/pg_ident.conf"

# Broad permissions for other runtime dirs to avoid service start failures
chmod -R 777 "$WORKSPACE/run" "$WORKSPACE/tmp" "$WORKSPACE/log_gitlab"

# --- 3. Configuration Setup ---
# Patch gitlab.rb if necessary to point to the current hostname/port
# (Optional: Only if your GitLab setup requires an external_url update)
sed -i "s|external_url .*|external_url 'http://$NODE:$PORT'|g" "$WORKSPACE/etc_gitlab/gitlab.rb"

# --- 4. Start the Fresh Instance ---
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

echo "Instance started. Launching Omnibus services via runsvdir..."
apptainer exec instance://$INSTANCE_NAME \
  /opt/gitlab/embedded/bin/runsvdir -P /opt/gitlab/service &

# --- 5. Service Readiness ---
echo "Waiting for GitLab to respond on http://$NODE:$PORT ..."
# GitLab takes a LONG time to start (often 2-3 minutes)
for i in $(seq 1 60); do
    CODE=$(curl -s -o /dev/null -w "%{http_code}" http://localhost:8023/-/health || echo "000")
    if [ "$CODE" = "200" ]; then
        echo "GitLab is healthy (HTTP 200)."
        break
    fi
    echo "  Attempt $i/60: HTTP $CODE (GitLab is still warming up), waiting 10s..."
    sleep 10
done

# Reset root password to known value — the SIF's original hash is unknown.
# Generate the hash using GitLab's embedded Ruby to guarantee bcrypt compatibility.
echo "Resetting GitLab root password..."
GITLAB_ROOT_HASH=$(apptainer exec instance://$INSTANCE_NAME \
    /opt/gitlab/embedded/bin/ruby \
    -e "require 'bcrypt'; puts BCrypt::Password.create('webarena1234!', cost: 10)" 2>/dev/null)
if [[ -z "$GITLAB_ROOT_HASH" ]]; then
    echo "WARNING: Failed to generate bcrypt hash — root password not reset"
else
    apptainer exec instance://$INSTANCE_NAME \
        /opt/gitlab/embedded/bin/psql \
        -h /var/opt/gitlab/postgresql \
        -U gitlab -d gitlabhq_production \
        -c "UPDATE users SET encrypted_password='${GITLAB_ROOT_HASH}', password_automatically_set=false, reset_password_token=NULL, reset_password_sent_at=NULL WHERE username='root';" \
    && echo "Root password reset to 'webarena1234!' (hash: ${GITLAB_ROOT_HASH})" \
    || echo "WARNING: Root password psql UPDATE failed — login may not work"
fi

# Update service discovery for the homepage
echo "$NODE" > "${NODEDIR:-$WORKDIR/../homepage}/.gitlab_node"

echo "=== GitLab Freshly Deployed ==="
echo "URL: http://$NODE:$PORT"
echo "SSH tunnel: ssh -L $PORT:$NODE:$PORT <username>@unity.rc.umass.edu"

# Keep alive for SLURM
sleep infinity & wait $!