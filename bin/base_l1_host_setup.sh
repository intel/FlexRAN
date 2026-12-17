#!/bin/bash
# Applies on the host the settings that FlexRAN l1.sh applies before starting l1app. They are not namespaced, so the
# containerized L1 cannot apply them itself. Run as root on the host once per boot, before starting the L1 container.
set -euo pipefail

if [[ "$EUID" -ne 0 ]]; then
  echo "error: run as root" >&2
  exit 1
fi

echo 1 > /proc/sys/kernel/core_uses_pid
sysctl -w kernel.sched_rt_runtime_us=-1
sysctl -w kernel.shmmax=2147483648
sysctl -w kernel.shmall=2147483648
systemctl stop irqbalance || true
echo 0 > /proc/sys/kernel/nmi_watchdog
echo 1 > /sys/module/rcupdate/parameters/rcu_cpu_stall_suppress

# Move the IRQs to the housekeeping cores given by the irqaffinity kernel parameter.
cmdline="$(cat /proc/cmdline)"
if [[ "$cmdline" == *irqaffinity=* ]]; then
  irq_cores="${cmdline#*irqaffinity=}"
  irq_cores="${irq_cores%% *}"
  for irq in $(ls /proc/irq | grep -v default_smp_affinity | grep -v 0 | grep -v 2); do
    echo "$irq_cores" > "/proc/irq/${irq}/smp_affinity_list" 2>/dev/null || true
  done
fi

# DPDK runtime directory shared between the L1 container (DPDK primary) and the O-DU (DPDK secondary).
mkdir -p /var/run/dpdk
