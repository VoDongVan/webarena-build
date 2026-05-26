#!/bin/bash
#SBATCH -J gitlab
#SBATCH -p cpu
#SBATCH -N 1
#SBATCH -c 8
#SBATCH --mem=16G
#SBATCH -t 28:00:00
#SBATCH -o /scratch3/workspace/vdvo_umass_edu-CS696_S26/webarena_build/gitlab/slurm_gitlab.out

echo "=== webarena_gitlab starting on $(hostname) at $(date) ==="
# NOTE: .gitlab_node is written by run_gitlab.sh AFTER the health check passes.
# Do NOT write it here — tests use it to gate requests.

bash /scratch3/workspace/vdvo_umass_edu-CS696_S26/webarena_build/gitlab/run_gitlab.sh

echo "=== Launching runsvdir ==="
apptainer exec instance://webarena_gitlab \
  /opt/gitlab/embedded/bin/runsvdir /opt/gitlab/service &
trap 'echo "=== SIGTERM received, shutting down webarena_gitlab gracefully ==="; apptainer instance stop webarena_gitlab; exit 0' TERM INT
sleep infinity & wait $!
