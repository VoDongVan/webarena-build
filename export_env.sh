#!/bin/bash
# export_env.sh — Source this to configure webarena/ for the HPC deployment.
# Usage: source webarena_build/export_env.sh
#
# Reads compute node hostnames from webarena_build/homepage/.<svc>_node files
# (written by each service's run_*.sh after it becomes healthy).

BUILDDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NODEDIR="$BUILDDIR/homepage"

_read_node() {
    local file="$NODEDIR/.$1_node"
    if [[ ! -f "$file" ]]; then
        echo "ERROR: $file not found. Is the $1 service running?" >&2
        return 1
    fi
    cat "$file" | tr -d '[:space:]'
}

SHOPPING_NODE=$(_read_node shopping)             || return 1
SHOPPING_ADMIN_NODE=$(_read_node shopping_admin) || return 1
REDDIT_NODE=$(_read_node reddit)                 || return 1
GITLAB_NODE=$(_read_node gitlab)                 || return 1
WIKIPEDIA_NODE=$(_read_node wikipedia)           || return 1
HOMEPAGE_NODE=$(_read_node homepage)             || return 1

export SHOPPING="http://${SHOPPING_NODE}:7770"
export SHOPPING_ADMIN="http://${SHOPPING_ADMIN_NODE}:7780/admin"
export REDDIT="http://${REDDIT_NODE}:9999"
export GITLAB="http://${GITLAB_NODE}:8023"
export WIKIPEDIA="http://${WIKIPEDIA_NODE}:8888/wikipedia_en_all_maxi_2022-05/A/User:The_other_Kiwix_guy/Landing"
export HOMEPAGE="http://${HOMEPAGE_NODE}:4399"
export MAP="http://placeholder:3000"   # No map service deployed; use --exclude_sites map

echo "WebArena env vars set:"
printf "  SHOPPING=%s\n"       "$SHOPPING"
printf "  SHOPPING_ADMIN=%s\n" "$SHOPPING_ADMIN"
printf "  REDDIT=%s\n"         "$REDDIT"
printf "  GITLAB=%s\n"         "$GITLAB"
printf "  WIKIPEDIA=%s\n"      "$WIKIPEDIA"
printf "  HOMEPAGE=%s\n"       "$HOMEPAGE"
printf "  MAP=%s (placeholder — map tasks excluded via --exclude_sites map)\n" "$MAP"
