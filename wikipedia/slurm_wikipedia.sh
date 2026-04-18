#!/bin/bash
#SBATCH -J wikipedia
#SBATCH -p cpu
#SBATCH -N 1
#SBATCH -c 2
#SBATCH --mem=8G
#SBATCH -t 24:00:00
#SBATCH -o /scratch3/workspace/vdvo_umass_edu-CS696_S26/webarena_build/wikipedia/slurm_wikipedia.out

echo "=== webarena_wikipedia starting on $(hostname) at $(date) ==="
# NOTE: .wikipedia_node is written by run_wikipedia.sh AFTER the readiness check passes.
# Do NOT write it here — tests use it to gate requests.

bash /scratch3/workspace/vdvo_umass_edu-CS696_S26/webarena_build/wikipedia/run_wikipedia.sh

echo "=== run_wikipedia.sh done, keeping node alive ==="
trap 'echo "=== SIGTERM received, shutting down webarena_wikipedia gracefully ==="; pkill -f "kiwix-serve" 2>/dev/null || true; exit 0' TERM INT
sleep infinity & wait $!
