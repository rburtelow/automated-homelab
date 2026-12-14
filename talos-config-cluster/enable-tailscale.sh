#!/usr/bin/env bash
#
# Start the tailscale system extension on every node (control planes too), make the
# kubelet report the tailnet address as the node's InternalIP, and pin Harbor's name,
# so containerd can pull harbor.drongo-bangus.ts.net/... images.
#
# Why not `tofu apply`: the tofu state and provider schemas are behind the live
# cluster (see the notes in worker_patch.tftpl), so this patches the live machine
# config with talosctl instead. The tofu templates carry the same settings for the
# record.
#
# Prerequisites:
#   1. ./upgrade.sh has run, so the nodes have the tailscale extension installed
#      (talosctl -n <ip> get extensions  ->  tailscale).
#   2. A reusable, tagged Tailscale auth key, passed as TS_AUTHKEY (never as an
#      argument or committed):
#        read -rs TS_AUTHKEY; export TS_AUTHKEY
#   3. Your tailnet ACL lets the key's tag reach the harbor proxy device on 443.
#
# Usage:
#   TS_AUTHKEY=... ./enable-tailscale.sh            # every worker
#   TS_AUTHKEY=... ./enable-tailscale.sh -n worker-04   # only matching nodes
#   ./enable-tailscale.sh --dry-run                 # show what would change (key not needed)
#
# No reboot: the extension service config and /etc/hosts apply live.

set -euo pipefail

HARBOR_TAILNET_IP="${HARBOR_TAILNET_IP:-100.65.54.11}"
HARBOR_HOST="harbor.drongo-bangus.ts.net"
TALOSCONFIG_PATH="${TALOSCONFIG:-$HOME/.talos/config}"
DRY_RUN=0
NODE_FILTER=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        -n|--node) NODE_FILTER="$2"; shift 2 ;;
        -h|--help) sed -n '2,/^set -/p' "$0" | sed '$d'; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

if (( ! DRY_RUN )) && [[ -z "${TS_AUTHKEY:-}" ]]; then
    echo "TS_AUTHKEY is not set (see the header of this script)" >&2
    exit 1
fi

talos() { talosctl --talosconfig "$TALOSCONFIG_PATH" "$@"; }

# Address nodes by LAN IP (talosctl keeps working after a node's kubernetes InternalIP
# flips to its tailnet address). Override with LAN_IPS="name=ip name=ip ...".
LAN_IPS="${LAN_IPS:-talos-homelab-cp-01=192.168.100.125 talos-homelab-cp-02=192.168.100.96 talos-homelab-cp-03=192.168.100.62 talos-homelab-worker-03=192.168.100.105 talos-homelab-worker-04=192.168.100.197 talos-homelab-worker-05=192.168.100.49 talos-homelab-worker-06=192.168.100.58 talos-homelab-worker-07=192.168.100.88}"
workers=$(tr ' ' '\n' <<< "$LAN_IPS" | tr '=' '\t')

while IFS=$'\t' read -r name ip; do
    [[ -n "$NODE_FILTER" && "$name" != *"$NODE_FILTER"* ]] && continue
    echo "==> $name ($ip)"

    if ! talos -n "$ip" get extensions -o json | jq -e 'select(.spec.metadata.name=="tailscale")' >/dev/null; then
        echo "    tailscale extension not installed yet; run ./upgrade.sh first. Skipping." >&2
        continue
    fi

    patch=$(mktemp)
    trap 'rm -f "$patch"' EXIT
    chmod 600 "$patch"
    cat > "$patch" <<EOF
machine:
  kubelet:
    nodeIP:
      validSubnets:
        - 100.64.0.0/10
  network:
    extraHostEntries:
      - ip: ${HARBOR_TAILNET_IP}
        aliases:
          - ${HARBOR_HOST}
---
apiVersion: v1alpha1
kind: ExtensionServiceConfig
name: tailscale
environment:
  - TS_AUTHKEY=${TS_AUTHKEY:-dry-run}
  - TS_HOSTNAME=${name}
EOF

    if (( DRY_RUN )); then
        talos -n "$ip" patch machineconfig --mode=no-reboot --dry-run --patch @"$patch" | sed 's/TS_AUTHKEY=.*/TS_AUTHKEY=<redacted>/'
    else
        talos -n "$ip" patch machineconfig --mode=no-reboot --patch @"$patch"
        echo "    patched. check: talosctl -n $ip service ext-tailscale; talosctl -n $ip read /etc/hosts | grep harbor"
    fi
    rm -f "$patch"
done <<< "$workers"
