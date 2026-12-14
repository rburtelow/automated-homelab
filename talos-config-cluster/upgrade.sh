#!/usr/bin/env bash
#
# Rolling Talos upgrade for the homelab cluster.
#
# The naive `for ip in $(kubectl get nodes ...); do talosctl upgrade; done` loop
# reliably stalls on worker-05/worker-06 because of two stacked drain blockers:
#
#   1. Single-instance CloudNativePG clusters (money-match, n8n-postgres,
#      ranch-management, diaper-party) get a `<name>-primary` PDB with
#      minAvailable:1. With exactly one pod that is ALLOWED DISRUPTIONS = 0
#      forever, so the eviction API can never succeed. A longer --drain-timeout
#      does not help; this is PDB arithmetic, not slowness.
#   2. Because those pods never leave, their Longhorn volumes stay attached, so
#      the node's instance-manager keeps running engine processes and Longhorn
#      keeps its instance-manager PDB at 0 allowed disruptions too.
#
# `kubectl delete pod` bypasses PDBs (unlike eviction), so this script cordons
# the node, deletes the pods that are structurally un-evictable, waits for
# Longhorn to release the node, and only then calls talosctl upgrade.
#
# 3. Longhorn's default node-drain-policy (block-if-contains-last-replica) keeps
#    every instance-manager PDB at 0 allowed disruptions on a cordoned node while
#    the volumes it serves still have replicas running there ("removing PDB is
#    blocked: replica ... has no pdb on another node"), even when each volume has
#    3 healthy replicas. The eviction then fails with "rate limiter would exceed
#    context deadline". So for the duration of this script we set the policy to
#    always-allow (restored on exit, even on failure) and compensate by refusing
#    to touch the next node until every attached volume is healthy again.
#
# Control planes are done first, one at a time, with an API-health gate between
# them -- back-to-back control plane reboots are what produced the
# "connection reset by peer" and "client rate limiter ... would exceed context
# deadline" errors in the old script's worker phase.
#
# `talosctl upgrade` can hang on its progress watcher after the node is already
# back (seen on worker-04). The script watches the node itself and moves on once
# it is on the target version and schematic; UPGRADE_TIMEOUT (default 2400 s)
# caps one node.
#
# Usage:
#   ./upgrade.sh                  # upgrade every node not already on target
#   ./upgrade.sh --dry-run        # show the plan, change nothing
#   ./upgrade.sh -n worker-05     # only nodes whose name matches this substring
#   ./upgrade.sh --evict-replicas # also drain Longhorn replicas off each node
#                                 # first (slow, forces full rebuilds; only
#                                 # needed if a drain blocks on a last replica)

set -euo pipefail

# qemu, scsi, linux-tools, tailscale
IMAGE="${IMAGE:-factory.talos.dev/nocloud-installer/1fe23d8a3706efa107317aa6e142001545a0997531b5a58f6383e8c2bb4dabdc:v1.14.8}"
TALOSCONFIG_PATH="${TALOSCONFIG:-$HOME/.talos/config}"
DRAIN_TIMEOUT="${DRAIN_TIMEOUT:-15m}"
# Hard cap on one `talosctl upgrade` (drain + install + reboot), in seconds.
UPGRADE_TIMEOUT="${UPGRADE_TIMEOUT:-2400}"
TARGET_VERSION="${IMAGE##*:}"
TARGET_SCHEMATIC="$(basename "${IMAGE%:*}")"

DRY_RUN=0
EVICT_REPLICAS=0
NODE_FILTER=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)        DRY_RUN=1; shift ;;
        --evict-replicas) EVICT_REPLICAS=1; shift ;;
        -n|--node)        NODE_FILTER="$2"; shift 2 ;;
        -h|--help)        sed -n '2,/^set -/p' "$0" | sed '$d'; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 1 ;;
    esac
done

log()  { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33m    ! %s\033[0m\n' "$*"; }
run()  { if (( DRY_RUN )); then printf '\033[2m    [dry-run] %s\033[0m\n' "$*"; else "$@"; fi; }

talos() { talosctl --talosconfig "$TALOSCONFIG_PATH" "$@"; }

# The factory schematic (extension set) a node is installed from. A schematic
# change at the same Talos version still needs an upgrade.
node_schematic() {
    talos -n "$1" get extensions -o json 2>/dev/null \
        | jq -r 'select(.spec.metadata.name=="schematic") | .spec.metadata.version' | head -1
}

# True once the node runs the target version and schematic and reports Ready.
# Only meaningful mid-upgrade: nodes already on both are skipped before we get here.
node_on_target() {
    local name="$1" ip="$2" os ready
    os=$(kubectl get node "$name" -o jsonpath='{.status.nodeInfo.osImage}' 2>/dev/null) || return 1
    [[ "$os" == *"$TARGET_VERSION"* ]] || return 1
    ready=$(kubectl get node "$name" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null) || return 1
    [[ "$ready" == "True" ]] || return 1
    [[ "$(node_schematic "$ip")" == "$TARGET_SCHEMATIC" ]]
}

# `talosctl upgrade` tracks progress over an event stream that can go quiet after
# the node reboots ("no events received in 5m, reconnecting") and then never
# returns, even though the node is already up. Run it in the background and
# watch the node itself:
#   - on target and Ready for 3 consecutive checks: stop the stuck watcher, success
#   - UPGRADE_TIMEOUT elapsed: success only if the node is on target, else failure
run_upgrade() {
    local name="$1" ip="$2" pid ok=0 deadline=$((SECONDS + UPGRADE_TIMEOUT)) rc=0

    if (( DRY_RUN )); then
        run talos upgrade -n "$ip" --image "$IMAGE" --drain-timeout "$DRAIN_TIMEOUT"
        return 0
    fi

    talos upgrade -n "$ip" --image "$IMAGE" --drain-timeout "$DRAIN_TIMEOUT" &
    pid=$!

    while kill -0 "$pid" 2>/dev/null; do
        if node_on_target "$name" "$ip"; then ok=$((ok + 1)); else ok=0; fi

        if (( ok >= 3 )); then
            warn "$name is up on $TARGET_VERSION but talosctl is still watching; stopping the watcher"
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            return 0
        fi
        if (( SECONDS >= deadline )); then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            if node_on_target "$name" "$ip"; then
                warn "upgrade of $name hit the ${UPGRADE_TIMEOUT}s cap, but the node is on target; continuing"
                return 0
            fi
            warn "upgrade of $name did not finish within ${UPGRADE_TIMEOUT}s and the node is not on target"
            return 1
        fi
        sleep 10
    done

    wait "$pid" || rc=$?
    return "$rc"
}

# ---------------------------------------------------------------------------
# Wait until the API server is serving and every node is Ready again.
# ---------------------------------------------------------------------------
wait_for_cluster() {
    local deadline=$((SECONDS + 600))
    info "waiting for API server and all nodes Ready..."
    while (( SECONDS < deadline )); do
        if kubectl get --raw /readyz >/dev/null 2>&1 \
           && ! kubectl get nodes --no-headers 2>/dev/null | grep -qv ' Ready'; then
            info "cluster healthy"
            return 0
        fi
        sleep 10
    done
    warn "cluster did not report healthy within 10m"
    return 1
}

# ---------------------------------------------------------------------------
# Longhorn node-drain-policy: relax for the run, always restore.
# ---------------------------------------------------------------------------
LH_POLICY_ORIG=""
lh_set_policy() {
    kubectl patch settings.longhorn.io node-drain-policy -n longhorn-system \
        --type merge -p "{\"value\":\"$1\"}" >/dev/null
}
lh_restore_policy() {
    [[ -n "$LH_POLICY_ORIG" ]] || return 0
    info "restoring Longhorn node-drain-policy to $LH_POLICY_ORIG"
    lh_set_policy "$LH_POLICY_ORIG" || warn "could not restore node-drain-policy; set it to '$LH_POLICY_ORIG' manually"
    LH_POLICY_ORIG=""
}
lh_relax_policy() {
    local cur
    cur=$(kubectl get settings.longhorn.io node-drain-policy -n longhorn-system \
          -o jsonpath='{.value}' 2>/dev/null || true)
    [[ -n "$cur" && "$cur" != "always-allow" ]] || return 0
    info "Longhorn node-drain-policy: $cur -> always-allow (restored on exit)"
    if (( DRY_RUN )); then info "[dry-run] (not changed)"; return 0; fi
    lh_set_policy always-allow
    LH_POLICY_ORIG="$cur"
}

# ---------------------------------------------------------------------------
# Block until every attached Longhorn volume is healthy (all replicas rebuilt).
# With drain protection off, this is what stops us taking a second replica.
# ---------------------------------------------------------------------------
wait_for_longhorn_healthy() {
    kubectl get crd volumes.longhorn.io >/dev/null 2>&1 || return 0
    (( DRY_RUN )) && return 0
    local deadline=$((SECONDS + 1800)) bad
    info "waiting for attached Longhorn volumes to be healthy..."
    while (( SECONDS < deadline )); do
        bad=$(kubectl get volumes.longhorn.io -n longhorn-system -o json 2>/dev/null \
              | jq -r '[.items[] | select(.status.state=="attached")
                        | select(.status.robustness!="healthy")] | length' 2>/dev/null || echo "?")
        [[ "$bad" == "0" ]] && { info "all attached volumes healthy"; return 0; }
        info "  $bad attached volume(s) not healthy yet (rebuilding?)..."
        sleep 20
    done
    warn "Longhorn volumes not healthy after 30m -- refusing to continue"
    return 1
}

# ---------------------------------------------------------------------------
# Delete pods on $1 that are covered by a PDB allowing 0 disruptions. These can
# never be evicted, so the drain would spin until it times out. This includes
# Longhorn's single-replica csi-attacher / csi-provisioner (minAvailable:1 with
# one pod); the cordoned node guarantees they reschedule elsewhere. Longhorn's
# instance-manager PDBs are skipped -- they clear on their own once the volumes
# these pods hold open get detached.
# ---------------------------------------------------------------------------
delete_unevictable_pods() {
    local node="$1" quiet="${2:-}" ns selector pods pod found=0

    while IFS=$'\t' read -r ns selector; do
        [[ -z "$ns" ]] && continue
        pods=$(kubectl get pods -n "$ns" -l "$selector" \
                 --field-selector "spec.nodeName=$node" \
                 -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)
        for pod in $pods; do
            found=1
            warn "$ns/$pod is behind a PDB with 0 allowed disruptions -- deleting it directly"
            info "(single-replica workload: expect ~1-2 min of downtime while it reschedules)"
            run kubectl delete pod -n "$ns" "$pod" --wait=false
        done
    done < <(kubectl get pdb -A -o json | jq -r '
        .items[]
        | select(.status.disruptionsAllowed == 0)
        | select(.spec.selector.matchLabels != null)
        | select(.metadata.name | startswith("instance-manager") | not)
        | [ .metadata.namespace,
            (.spec.selector.matchLabels | to_entries
             | map("\(.key)=\(.value)") | join(",")) ]
        | @tsv')

    (( found )) || [[ -n "$quiet" ]] || info "no PDB-blocked pods on this node"
}

# ---------------------------------------------------------------------------
# Deleting a singleton pod off node A can land it on node B -- and if B is the
# next node queued for upgrade, it arrives after B's pre-drain scan and blocks
# B's drain. (Exactly how n8n-postgres-1 hopped worker-05 -> worker-06.) So keep
# reaping un-evictable pods for as long as the drain is running. The node is
# already cordoned, so nothing we delete can land back on it.
# ---------------------------------------------------------------------------
reap_unevictable_pods() {
    local node="$1"
    while true; do
        sleep 15
        delete_unevictable_pods "$node" quiet || true
    done
}

# ---------------------------------------------------------------------------
# Longhorn: wait for the node to stop hosting engine/replica processes so its
# instance-manager PDB goes away. With --evict-replicas, actively migrate
# replicas off first (needed only when a drain blocks on a last replica).
# ---------------------------------------------------------------------------
longhorn_release_node() {
    local node="$1" deadline

    kubectl get nodes.longhorn.io -n longhorn-system "$node" >/dev/null 2>&1 || {
        info "not a Longhorn node, skipping"
        return 0
    }

    if (( EVICT_REPLICAS )); then
        info "requesting Longhorn replica eviction off $node"
        # allowScheduling:false must land first or Longhorn rejects evictionRequested
        run kubectl patch nodes.longhorn.io "$node" -n longhorn-system --type merge \
            -p '{"spec":{"allowScheduling":false,"evictionRequested":true}}'
        deadline=$((SECONDS + 1800))
        while (( SECONDS < deadline )); do
            local left
            left=$(kubectl get replicas.longhorn.io -n longhorn-system -o json \
                   | jq -r --arg n "$node" '[.items[] | select(.spec.nodeID==$n)] | length')
            [[ "$left" == "0" ]] && break
            info "  $left replica(s) still on $node..."
            sleep 20
        done
    fi

    # Give Longhorn a head start detaching the volumes whose pods we just
    # deleted. This is a courtesy wait, not a gate: an instance-manager PDB also
    # sits at 0 allowed disruptions when it holds engines for perfectly
    # evictable pods, and those only clear once the drain itself evicts them.
    # So we bound this short and let --drain-timeout handle the rest.
    info "waiting for Longhorn to release instance-manager on $node"
    (( DRY_RUN )) && { info "(skipped in dry run)"; return 0; }
    deadline=$((SECONDS + 180))
    while (( SECONDS < deadline )); do
        local blocked replicas
        # The instance-manager PDB carries no labels of its own -- the node name
        # only appears inside its selector, so match on that.
        blocked=$(kubectl get pdb -n longhorn-system -o json 2>/dev/null \
                  | jq -r --arg n "$node" '[.items[]
                      | select(.spec.selector.matchLabels["longhorn.io/node"] == $n)
                      | select(.status.disruptionsAllowed == 0)] | length')
        [[ "$blocked" == "0" ]] && { info "instance-manager is evictable"; return 0; }
        replicas=$(kubectl get replicas.longhorn.io -n longhorn-system -o json \
                   | jq -r --arg n "$node" '[.items[] | select(.spec.nodeID==$n and .status.currentState=="running")] | length')
        info "  instance-manager still pinned ($replicas running replica(s) on node)..."
        sleep 15
    done

    info "instance-manager PDB still present; letting the drain evict it"
    return 0
}

longhorn_restore_scheduling() {
    local node="$1"
    (( EVICT_REPLICAS )) || return 0
    info "restoring Longhorn scheduling on $node"
    run kubectl patch nodes.longhorn.io "$node" -n longhorn-system --type merge \
        -p '{"spec":{"allowScheduling":true,"evictionRequested":false}}'
}

# ---------------------------------------------------------------------------
upgrade_node() {
    local name="$1" ip="$2" role="$3"

    log "$name ($ip, $role)"

    if [[ "$role" == "worker" ]]; then
        wait_for_longhorn_healthy || return 1
        info "cordoning"
        run kubectl cordon "$name"
        delete_unevictable_pods "$name"
        longhorn_release_node "$name"
    fi

    local watcher="" rc=0
    if [[ "$role" == "worker" ]] && (( ! DRY_RUN )); then
        info "reaping pods that reschedule onto $name mid-drain"
        reap_unevictable_pods "$name" &
        watcher=$!
    fi

    info "upgrading to $TARGET_VERSION (drain timeout $DRAIN_TIMEOUT)"
    run_upgrade "$name" "$ip" || rc=$?

    if [[ -n "$watcher" ]]; then
        kill "$watcher" 2>/dev/null || true
        wait "$watcher" 2>/dev/null || true
    fi

    if (( rc != 0 )); then
        warn "upgrade of $name FAILED -- leaving it cordoned and stopping"
        warn "investigate, then re-run; already-upgraded nodes are skipped"
        return 1
    fi

    if [[ "$role" == "worker" ]]; then
        longhorn_restore_scheduling "$name"
        info "uncordoning"
        run kubectl uncordon "$name"
    fi

    wait_for_cluster || return 1
    [[ "$role" == "worker" ]] && { wait_for_longhorn_healthy || return 1; }
    return 0
}

# ---------------------------------------------------------------------------
log "target: $TARGET_VERSION"
info "image: $IMAGE"
(( DRY_RUN )) && warn "dry run -- nothing will be changed"

trap lh_restore_policy EXIT
lh_relax_policy

nodes=$(kubectl get nodes -o json | jq -r '
    .items[]
    | [ .metadata.name,
        (.status.addresses[] | select(.type=="InternalIP") | .address),
        (if .metadata.labels["node-role.kubernetes.io/control-plane"] then "cp" else "worker" end),
        (.status.nodeInfo.osImage | capture("(?<v>v[0-9]+\\.[0-9]+\\.[0-9]+)").v) ]
    | @tsv')

# Any node left cordoned by a previous failed run needs picking back up.
while IFS=$'\t' read -r name ip role version; do
    [[ -n "$NODE_FILTER" && "$name" != *"$NODE_FILTER"* ]] && continue
    if [[ "$version" == "$TARGET_VERSION" ]] \
       && [[ "$(kubectl get node "$name" -o jsonpath='{.spec.unschedulable}')" == "true" ]]; then
        warn "$name is already on $TARGET_VERSION but still cordoned -- uncordoning"
        run kubectl uncordon "$name"
    fi
done <<< "$nodes"

pending=0
# Control planes first, one at a time, then workers.
for want_role in cp worker; do
    while IFS=$'\t' read -r name ip role version; do
        [[ "$role" == "$want_role" ]] || continue
        [[ -n "$NODE_FILTER" && "$name" != *"$NODE_FILTER"* ]] && continue
        if [[ "$version" == "$TARGET_VERSION" && "$(node_schematic "$ip")" == "$TARGET_SCHEMATIC" ]]; then
            info "skip $name -- already on $TARGET_VERSION with schematic ${TARGET_SCHEMATIC:0:12}"
            continue
        fi
        pending=$((pending + 1))
        upgrade_node "$name" "$ip" "$role" || exit 1
    done <<< "$nodes"
done

log "done"
if (( pending == 0 )); then
    info "every node was already on $TARGET_VERSION with schematic ${TARGET_SCHEMATIC:0:12}"
fi
kubectl get nodes -o wide
