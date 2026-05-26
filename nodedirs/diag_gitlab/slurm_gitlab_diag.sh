#!/bin/bash
#SBATCH -J gitlab_diag
#SBATCH -p cpu
#SBATCH -N 1
#SBATCH -c 8
#SBATCH --mem=16G
#SBATCH -t 4:00:00
#SBATCH -o /scratch3/workspace/vdvo_umass_edu-CS696_S26/webarena_build/nodedirs/diag_gitlab/diag_%j.out

bash /scratch3/workspace/vdvo_umass_edu-CS696_S26/webarena_build/nodedirs/diag_gitlab/run_gitlab_diag.sh
