#!/usr/bin/env bash
# Keep the PPP peer behind a dedicated bridge and network namespace.
set -euo pipefail

mode=$1
namespace=$2
tap=$3
bridge=$4
veth=$5
peer=$6
options=$7
case "$mode" in
  start)
    for command in ip pppoe-server pppd; do command -v "$command" >/dev/null; done
    sudo modprobe ppp_generic
    sudo test -c /dev/ppp
    sudo ip netns add "$namespace"
    sudo ip link add "$bridge" type bridge
    sudo ip link set "$bridge" up
    sudo ip tuntap add "$tap" mode tap user "$(id -u)"
    sudo ip link set "$tap" master "$bridge" up
    sudo ip link add "$veth" type veth peer name "$peer" netns "$namespace"
    sudo ip link set "$veth" master "$bridge" up
    sudo ip -n "$namespace" link set lo up
    sudo ip -n "$namespace" link set "$peer" up
    exec sudo ip netns exec "$namespace" pppoe-server -F -I "$peer" \
      -L 198.18.55.1 -R 198.18.55.2 -N 1 -O "$options"
    ;;
  stop)
    if sudo ip netns list | awk '{print $1}' | grep -Fxq "$namespace"; then
      while read -r pid; do
        test -z "$pid" || sudo kill "$pid" 2>/dev/null || true
      done < <(sudo ip netns pids "$namespace")
      sudo ip netns delete "$namespace"
    fi
    sudo ip link delete "$veth" 2>/dev/null || true
    sudo ip link delete "$tap" 2>/dev/null || true
    sudo ip link delete "$bridge" 2>/dev/null || true
    ;;
  *)
    exit 2
    ;;
esac
