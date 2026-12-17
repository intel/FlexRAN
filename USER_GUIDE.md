# FlexRAN L1 Container User Guide

## FlexRAN™ Container Image

Since 2022, Intel FlexRAN team is publishing container images. The purpose is to make it easier for potential users to
evaluate the software. The container image includes only binaries, runtime dependency libraries, configuration files and
several typical cases. NDA customers of Intel can get the corresponding source code, more test cases and support from the
Intel FlexRAN team. New users who want to do a quick evaluation can follow this guide. For further information, contact
the Intel FlexRAN marketing team.

This guide is for someone who has the FlexRAN L1 image (`flexran-l1:26.11-<isa>`) and wants to run it on their own
server. It is the only document needed to run the container; the image is built from a licensed FlexRAN installation and
is not rebuilt by the user. `<isa>` is the instruction set of the image (`avx2`, `avx512`, `snc`, `spr` or `gnrd`, see
step 2). This package contains the `avx2` image, which is used in the examples.

The container runs only the L1 (`l1app`, O-RAN split 7.2). It talks to the O-RU through a fronthaul VF, to the FEC
accelerator through a FEC VF, and to the O-DU through shared memory. The O-DU and the CU run outside the container, on
the host or in other containers of the same node.

> [!IMPORTANT]
> **The O-DU and the L1 must run on the same server.** The WLS interface between them is not a network connection but a
> shared memory region in the huge pages, with a process-shared mutex and semaphore, so both processes must run on the
> same host and the same kernel (directly on the host, or in containers of that node that share the same directories).
> They cannot be placed on different servers or in different virtual machines. The CU can run elsewhere.

```
  host / other containers                                FlexRAN L1 container
  ┌────────────────────┐   WLS (DPDK shared memory)   ┌──────────────────────────┐
  │ odu (split 6)      │◄────────────────────────────►│ l1app (DPDK primary)     │──► 7.2 FH VF ──► O-RU
  │ DPDK secondary     │  /dev/hugepages, /var/run/dpdk│                          │──► FEC VF
  └────────────────────┘                              └──────────────────────────┘
```

The O-DU attaches to the L1 as a DPDK secondary process to reach the WLS shared memory. For that, the container shares
with the host the huge page directory (`/dev/hugepages`, at the same path) and the DPDK runtime directory
(`/var/run/dpdk`). No IPC, PID or network namespace is shared. The L1 runs as root, as the DPDK runtime and huge page
files are only accessible to their owner, which must be the same user as the O-DU. The container gets the `SYS_NICE` and
`IPC_LOCK` capabilities and only the VFIO devices of the VFs it uses.

## Release Contents

Run every command of this guide from the repository root unless a section says otherwise:

```text
FlexRAN/
├── README.md
├── USER_GUIDE.md
├── image/
│   ├── Containerfile
│   ├── build_image.sh
│   ├── build_all.sh
│   └── entrypoint.sh
├── bin/
│   ├── run_l1_container.sh
│   ├── check_platform.sh
│   ├── apply_config_overrides.sh
│   ├── base_l1_host_setup.sh
│   └── overrides.env.example
├── common/
│   └── isa_profiles.sh
└── bom/
    └── BOM_flexran_l1.txt
```

Load the image of your ISA (see step 2 to choose it) on the server:

```bash
docker pull intel/flexran_l1_spree:v26.11        # e.g. pull the spree image
```

The images contain Intel FlexRAN and oneAPI binaries and are for licensed users only.

## 1. Prerequisites

On the server:

| Item | Requirement |
|---|---|
| CPU | Intel, supporting the ISA of the image (see step 2). |
| OS and kernel | Ubuntu 24.04 LTS or newer with a real-time (`PREEMPT_RT`) kernel, e.g. `6.8.1-1002-realtime`, see below. The container image itself is based on Ubuntu 26.04. |
| Tuning | The `tuned` `realtime` profile with the isolated cores set, and the kernel command line below. |
| Server | The L1 and the O-DU run on this same server (shared memory interface). |
| Huge pages | 1 GB pages, mounted on `/dev/hugepages`, with at least the `dpdkMemorySize` of the configuration (4 GB by default) free, plus what the O-DU needs. |
| Fronthaul NIC | One VF connected to the O-RU, bound to `vfio-pci`. |
| FEC accelerator | The FEC VF bound to `vfio-pci`, and its PF configured (`pf_bb_config`) with the same VF token as `dpdkVfioVfToken` in `phycfg_xran.xml`. Without an accelerator, set `dpdkBasebandFecMode` to 0 (software FEC). |
| Time sync | PTP and `phc2sys` synchronizing the system clock to the O-RU. |
| Cores | Isolated cores for the L1 threads. With hyperthreading, both threads of a core go to the L1 or stay idle (see the hyperthreading rule below and step 4). |
| Engine | `podman` (or `docker`), and root access. |
| O-DU | The BASE split 6 O-DU with the FlexRAN plugin, built with the same DPDK version as the L1, running as root, on the same server as the L1. |

### Operating System, Kernel, and Tuning

The container uses the kernel of the host, so the real-time configuration is done on the host before the container is
started. The container image is made on Ubuntu 26.04 and carries its own user space (glibc 2.43, libraries), so the host
can run Ubuntu 24.04 LTS or any newer release: only the kernel and the container engine come from the host.
The L1 runs its threads with real-time priorities (96 and 99 in the default configuration) on dedicated cores and must
not be preempted or delayed by the kernel or by other work, as a slot has to be processed within 500 us. A standard
kernel does not give that determinism.

Validated host:

| | |
|---|---|
| OS | Ubuntu 24.04 LTS |
| Kernel | `6.8.1-1002-realtime`, `PREEMPT_RT` (`uname -v` shows `PREEMPT_RT`) |
| Engine | podman 4.9.3 |
| CPU governor | `performance` |
| Hyperthreading | on (1 socket, 32 cores, 64 CPUs, siblings N and N+32) |
| Huge pages | 50 x 1 GB, reserved at boot |

On Ubuntu 24.04 the real-time kernel is installed with Ubuntu Pro: `sudo pro attach <token>`, then
`sudo pro enable realtime-kernel`, then reboot into it.

**Kernel command line.** An example, based on the command line of the validated host, a one-socket, 32-core server with hyperthreading on
(64 logical CPUs, core N paired with CPU N+32). The CPUs `0,31,32,63` (physical cores 0 and 31 with their siblings) are
kept for the operating system and the CPUs `1-30,33-62` are isolated:

```
intel_iommu=on iommu=pt vfio_pci.enable_sriov=1 vfio_pci.disable_idle_d3=1
hugepagesz=1G hugepages=8 hugepagesz=2M hugepages=0 default_hugepagesz=1G
kthread_cpus=0,31,32,63 irqaffinity=0,31,32,63 skew_tick=1 tsc=reliable
isolcpus=managed_irq,domain,1-30,33-62 nohz=on nohz_full=1-30,33-62 rcu_nocb_poll rcu_nocbs=1-30,33-62
rcupdate.rcu_normal_after_boot=1 nosoftlockup tsc=nowatchdog nmi_watchdog=0 softlockup_panic=0 mce=off audit=0
```

| Parameter | Purpose |
|---|---|
| `intel_iommu=on iommu=pt` | Enables the IOMMU in pass-through mode, needed to give the VFs and the FEC VF to the container with `vfio-pci`. |
| `vfio_pci.enable_sriov=1 vfio_pci.disable_idle_d3=1` | Lets `vfio-pci` create VFs, and keeps the devices out of the D3 power state. |
| `default_hugepagesz=1G hugepagesz=1G hugepages=<n>` | Reserves 1 GB huge pages at boot. Reserve enough for the L1 (`dpdkMemorySize`), the O-DU and the DPDK overhead; 8 in the example. |
| `isolcpus=managed_irq,domain,<cores>` `nohz_full=<cores>` `rcu_nocbs=<cores>` `rcu_nocb_poll` | Removes the isolated cores from the scheduler, the timer tick, RCU callbacks and managed interrupts, so only the L1 and the O-DU run there. |
| `kthread_cpus=<cores>` `irqaffinity=<cores>` | Keeps the kernel threads and the interrupts on the cores left for the operating system. `base_l1_host_setup.sh` moves the IRQs to the `irqaffinity` cores. |
| `skew_tick=1` | Staggers the timer tick of the cores. |
| `tsc=reliable tsc=nowatchdog` `nosoftlockup` `nmi_watchdog=0` `softlockup_panic=0` `mce=off` `audit=0` | Removes watchdogs and checks that interrupt the real-time cores. |

Choose the isolated cores for your CPU: keep at least one physical core per socket for the operating system (here the
first and last physical core, with their siblings), isolate the others, and use only isolated cores in the L1 and O-DU
configuration. Add the parameters in `/etc/default/grub` (`GRUB_CMDLINE_LINUX`), run `sudo update-grub`, reboot, and
check them with `cat /proc/cmdline`.

**Hyperthreading.** The L1 runs with hyperthreading on or off, but the two threads of a physical core share its
execution units and caches, so the rule for them is strict:

- **Give both siblings of a core to the same owner.** Either both go to the L1, or both stay idle. Do not give one
  thread to the L1 and use its sibling for anything else (the O-DU, the CU, the operating system, another container,
  monitoring, a shell). A busy sibling takes execution resources from the L1 thread and adds jitter to it, and slot
  deadlines can be missed even when each thread looks lightly loaded.
- **Isolate both siblings.** Isolate whole pairs in `isolcpus`, `nohz_full`, `rcu_nocbs` and `isolated_cores`, as above
  (`1-30,33-62` isolates the pairs 1/33 to 30/62), and keep whole pairs for the operating system (`0,32` and `31,63`).
- **A sibling that the L1 does not use must stay idle**, with nothing scheduled on it. If the L1 needs only one thread of
  a pair, either add the other thread to the L1 configuration too (for example in a worker mask) or leave it unused,
  but do not assign it to a different workload.
- **Same for the O-DU.** Give the O-DU whole pairs too, so that the L1 and the O-DU never share a physical core.

List the pairs of your CPU before choosing the cores:

```bash
lscpu -e=CPU,CORE,SOCKET                     # CPUs with the same CORE value are siblings
cat /sys/devices/system/cpu/cpu1/topology/thread_siblings_list     # 1,33
cat /sys/devices/system/cpu/smt/active       # 1 when hyperthreading is on
```

If you cannot keep the siblings idle, turn hyperthreading off in the BIOS (or with `nosmt` on the kernel command line,
or at run time with `echo off | sudo tee /sys/devices/system/cpu/smt/control`), and then isolate single cores.

**`tuned` realtime profile.** The host uses `tuned` with the `realtime` profile, which applies the isolation settings
above and the runtime settings that the L1 needs:

```bash
sudo apt install tuned
# /etc/tuned/realtime-variables.conf
isolated_cores=1-30,33-62
isolate_managed_irq=Y
sudo tuned-adm profile realtime
sudo reboot
tuned-adm active                 # Current active profile: realtime
```

The profile adds `isolcpus`, `nohz_full`, `rcu_nocbs`, `rcu_nocb_poll`, `nosoftlockup` and `tsc=nowatchdog` to the kernel
command line for the `isolated_cores`, sets `kernel.sched_rt_runtime_us=-1` (no real-time throttling), moves the kernel
workqueues and `irqbalance` off the isolated cores, ignores corrected machine check errors, sets the CPU latency to
the minimum (`force_latency=-1`), and includes the `network-latency` profile. Without it the container starts but misses
slots. `base_l1_host_setup.sh` (step 3) repeats some of the settings that are not namespaced, so they are in place even if
the profile was not applied.

The `performance` CPU governor is not set by the profile; set it with `sudo cpupower frequency-set -g performance` (package
`linux-tools-generic`) or an equivalent, once per boot.

Check the result before starting the container:

```bash
uname -v                                            # ... PREEMPT_RT ...
cat /sys/devices/system/cpu/isolated                # 1-30,33-62
cat /sys/devices/system/cpu/cpu3/cpufreq/scaling_governor    # performance
grep -i huge /proc/meminfo                          # HugePages_Total, free pages
sysctl kernel.sched_rt_runtime_us                  # -1
```

## 2. Select the Container Image

The L1 is built for an instruction set (ISA), and the `l1app` of an ISA does not run on a CPU that does not support it.
One image exists per ISA, tagged `flexran-l1:26.11-<isa>`, and a package contains the images of some of them (`avx2` in
this package). Each ISA includes the features of the previous one, so a CPU runs its own ISA and the lower ones, slower:

| ISA | CPU | Needs, on top of the previous ISA |
|---|---|---|
| `avx2` | Haswell and later | AVX2, FMA, BMI1/2, F16C, MOVBE, LZCNT |
| `avx512` | Ice Lake-SP and later | AVX-512 F, CD, BW, DQ, VL, VNNI and VBMI |
| `snc` | Sunny Cove, Ice Lake-SP and later | AVX-512 IFMA, VBMI2, BITALG, VPOPCNTDQ, VAES, VPCLMULQDQ, GFNI, SHA, RDPID |
| `spr` | Golden Cove, Sapphire Rapids and later | AVX-512 FP16, AVX-VNNI |
| `gnrd` | Granite Rapids-D and later | AVX-512 BF16, AMX tile, INT8, BF16 and FP16 (the host kernel must expose AMX, `amx_tile` in `/proc/cpuinfo`) |

Skylake-SP and Cascade Lake CPUs have no VBMI, so they run only the `avx2` image. Every ISA needs a `GenuineIntel` CPU.
The `avx2` image of this package runs on any Intel server CPU from Haswell on.


Check the CPU and the locally available images with the provided script:

```bash
./bin/check_platform.sh
./bin/check_platform.sh -c <isa>  # exit status 0 means supported, e.g. -c avx2
```

`bin/run_l1_container.sh` runs the image of the highest ISA that the CPU supports among the loaded images, or the one given
with `-I <isa>` (or `-i <image>`). The container refuses to start on a CPU that lacks the features of its ISA, and lists
what is missing. If the package has a single image, it is the one used.

## 3. Prepare the Host

Run the provided host setup once per boot before starting the L1 container:

```bash
sudo ./bin/base_l1_host_setup.sh
```

It applies the kernel settings that the container cannot set itself: real-time scheduling limits, IRQ affinity,
`irqbalance` off, and it creates `/var/run/dpdk`. Check also that the VFs are bound to `vfio-pci` and that PTP is locked.

## 4. Configure the L1

The container needs two files, `phycfg_xran.xml` (L1) and `xrancfg_sub6.xml` (fronthaul). The image holds working
defaults for a reference setup (100 MHz TDD, 4T4R). Export them with the provided run script:

```bash
sudo ./bin/run_l1_container.sh -x ./myconfig
```

Edit the copies for your server and O-RU. The parameters that usually differ:

| File | Parameters |
|---|---|
| `phycfg_xran.xml` | `systemThread`, `wlsNrtThread`, `phyStatsLogThread`, `timerThread`, `radioDpdkMaster`, `BbuPoolThreadDefault_0_63` and `_64_127`: the cores. |
| | `dpdkBasebandFecMode`, `dpdkBasebandDevice` (FEC VF PCIe address), `dpdkDMADevice`, `dpdkVfioVfToken`, `dpdkIovaMode`: the accelerator. |
| | `dpdkFilePrefix`, `wls_dev_name0`, `wlsMacMemorySize`, `wlsPhyMemorySize`: must match the O-DU. |
| | `dpdkMemorySize`, `dpdkMemorySizeLimit`: huge page memory in MB. |
| | `Rx0DbfsRadioPower`, `dliq_fscale`, `rru_workaround`: depend on the O-RU. |
| `xrancfg_sub6.xml` | `PciBusAddoRu0Vf0` (fronthaul VF PCIe address), `oRuRem0Mac0` (O-RU MAC address), `xRANThread`, `xRANWorker`: the fronthaul VF and cores. |
| | `T1a_*`, `T2a_*`, `Ta3_*`, `Ta4_*`, `Tadv_cp_dl`: timing windows, from the O-RU vendor. |
| | `xranCompMethod`, `xraniqWidth`, `xranFsOffset`, `xranPrachFsOffset`, `oRu0eAxCbitwidth`, `oRu0PrbElemDl0`, `oRu0PrbElemUl0`: IQ format and layout, must match the O-RU and the bandwidth. |

Cell parameters such as bandwidth, numerology, TDD pattern and number of antennas come from the O-DU, not from these
files. The fronthaul sections (RBs, eAxC layout) must still be consistent with them.

The default cores of the files are the CPUs 10 to 17 (system, radio, BBU pool `0xF000` and fronthaul threads) and CPU 0\nfor the timer thread. With
hyperthreading, the siblings of the cores you choose (42 to 49 on the validated host) must be isolated and left idle, or
also given to the L1; do not use them for the O-DU or anything else (see the hyperthreading rule in step 1).

Two ways to apply changes:

- **Edit the files** and run with `-c ./myconfig`. This is needed for any parameter that is not in the files.
- **Override single values** without editing, with `-o` (or a file with `-f`):

  ```bash
  sudo ./bin/run_l1_container.sh -c ./myconfig \
      -o PHYCFG_systemThread="10, 0, 0" \
      -o XRANCFG_PciBusAddoRu0Vf0=0000:3f:19.0
  ```

[`bin/overrides.env.example`](bin/overrides.env.example) lists common overrides. An override of a tag that is
not in the file, or appears more than once, stops the container before it starts, so typos are not silently ignored.

## 5. Start the L1 Container

```bash
sudo ./bin/run_l1_container.sh -c ./myconfig          # attached: the l1app console is your terminal
sudo ./bin/run_l1_container.sh -c ./myconfig -d       # detached; attach with: podman attach flexran-l1
```

The script checks the overrides, finds the VFIO devices of the VFs named in your configuration and passes them to the
container. It stops with an error if none of them is bound to `vfio-pci`. Options:

| Option | Meaning |
|---|---|
| `-I <isa>` / `-i <image>` | Choose the ISA or an image tag. Default: the highest ISA the CPU supports among the loaded images. |
| `-c <dir>` | Configuration directory (default: the files in the image). |
| `-o k=v` / `-f file` | Overrides. |
| `-l <dir>` | Host directory for the logs (default `/var/log/flexran-l1`). |
| `-n <name>` | Container name (default `flexran-l1`). |
| `-H <dir>` | Host huge page directory (default `/dev/hugepages`). |
| `-p` | Privileged container instead of passing only the VFIO devices. |
| `-d` | Detached. |
| `-x <dir>` | Only export the default configuration files, and exit. |

Without arguments, the container runs the launcher `bin/nr5g/gnb/l1/base/l1.sh`, which pins the `l1app` main thread to the
system thread core and mutes the start-up and shutdown messages of `l1app`; set `PRINT_VERBOSE=1` in the environment to
see them. Arguments after `--` are given to `l1app` directly instead, bypassing the launcher.

When the L1 is up, the console prints a status block every five seconds: fronthaul packet rates and errors, PDSCH and
PUSCH throughput, BLER and SNR, and PUCCH statistics. Step 9 explains each line.

## 6. Start the O-DU

The O-DU attaches to the L1 as a DPDK secondary process. Its configuration must match the L1:

| O-DU setting | Must equal |
|---|---|
| `flexran.wls_devname` | `wls_dev_name0` of `phycfg_xran.xml` (`wls0`). |
| `hal.eal_args`: `--file-prefix` | `dpdkFilePrefix` (`gnb0`). |
| `hal.eal_args`: `--iova-mode` | The IOVA mode of the L1 (`dpdkIovaMode`: 1 is `va`). |
| `hal.eal_args`: `-c` | An isolated core that the L1 does not use. |

```
hal:
  eal_args: "--proc-type=secondary --file-prefix gnb0 -c 0x20 --iova-mode=va -a0000:00:00.0"
```

Run the O-DU as root, like the L1. The L1 and the O-DU can be started in either order: the O-DU waits for the L1. The
cell comes up once the O-DU configures and starts the cell through the FAPI procedure, and the L1 then reports packets
from the O-RU.

## 7. Collect and Review Logs

The container writes its logs (`PhyStats-*.txt`, `phy_tracelog_<wls>_<time>.log`, and other L1 files) to
`/var/log/flexran-l1` in the container, which is the host directory given with `-l`. They stay on the host after the
container is removed, and their names carry the start time, so each run has its own files. To use another path inside
the container, set `PHYCFG_L1LogPath`.

The console output of a detached container is available with `podman logs flexran-l1`.

## 8. Stop the System

Stop the O-DU, then the container with `podman stop flexran-l1`. The container is removed automatically (`--rm`). If a
new start fails with DPDK errors after the container was killed rather than stopped, check `/var/run/dpdk` and the huge
page directory for stale files of the prefix `gnb0` left by the previous run.

## 9. Validation Results

The L1 of this image was validated end to end with a Benetel O-RU and a TM500 UE emulator:

```
TM500 ──(RF)── Benetel O-RU ──(O-RAN 7.2 fronthaul, PTP)── FlexRAN L1 (this image) ──(WLS)── O-DU split 6 + FlexRAN plugin ── CU
```

| Item | Setting |
|---|---|
| O-RU | Benetel |
| UE | TM500 |
| L1 | FlexRAN 26.11, commit `4d2a2bed2`, ISA `avx2`, DPDK 25.11.0 |
| FEC | Hardware accelerator (BBDEV `0000:f7:00.1`) |
| Cell | one 100 MHz TDD cell, 30 kHz SCS (numerology 1), 273 PRBs, 4T4R, PCI 21, slot pattern `DL DL DL SP UL` (period 5) |
| Fronthaul | O-RAN 7.2, block floating point, 9-bit IQ |
| Higher layers | BASE split 6 O-DU with the FlexRAN plugin, and the CU, outside the L1 container |

One run covered the following scenarios, in this order, on the same attached UE (times are the `Time:` of the
tracelog):

| Scenario | Time | Result |
|---|---|---|
| Cell up, no UE attached | 0:05 to 1:10 | Only broadcast signalling is sent (`PDSCH` 4 kbps). Fronthaul `Tx` and `Rx` rates are constant. |
| Attach | 1:15 to 1:25 | The L1 detects the PRACH preamble, the UE attaches, and `PUCCH` format 1 and 2 are received. |
| Downlink only | 1:30 to 1:50 | `PDSCH` about 1.2 Gbps, 4 layers, average MCS about 24.5, 0 retransmissions. |
| Downlink and uplink | 1:55 to 2:30 | `PDSCH` about 1.2 Gbps and `PUSCH` 102.9 Mbps at MCS 27, BLER 0.00%. |
| Uplink only | 2:35 to 2:50 | `PUSCH` 105.4 to 105.7 Mbps at MCS 27, BLER 0.10 to 0.31%. |

Throughout the run, all fronthaul uplink packets arrived inside the receive window (`Rx packets total` equals `on time`,
except one packet out of about 4 million at 2:30). The BBDEV statistics at shutdown show `Enqueued (9677984) |
Dequeued (9677984) | Enqueue Errors (0) | Dequeue Errors (0)`.

Only this O-RU and UE were tested. Other O-RUs need their own fronthaul timing and IQ settings in `xrancfg_sub6.xml`
(see step 4), and were not validated. The image build also checks that the bill of materials resolves against the
`l1app` and SDK tree and that every shared library of `l1app` is resolved, and the entrypoint refuses to start on a CPU
that does not support the ISA of the image.

### Sample Tracelog Output

The L1 prints a status block every five seconds on its console. The same text is saved in
`phy_tracelog_<wls>_<start time>.log` in the log directory (see [7. Collect and Review Logs](#7-collect-and-review-logs)), with colour escape codes, which are
removed here. The start of the log identifies the build and the cell:

```
5GNR PHY Application
Base Version
L1 StartTime [2026_11_25_18_23_28]
FEC is accelerated through BBDEV: 0000:f7:00.1
L1 version 26.11, commit 4d2a2bed2, ISA avx2, DPDK DPDK 25.11.0
Cell[0]: PCI 21, TDD, BW 100 MHz, FFT 4096, 4T4R, PointA 3303120, SSB 3311040, TDD period 5
    Slot:       0    1    2    3    4
        0      DL   DL   DL   SP   UL
```

**Attach.** The first blocks with a UE. In the second one the MAC starts scheduling data, `API errors DL 1 UL 1` is the
only API error of the run (a single SFN/slot check failure, not repeated), and the UE reports HARQ ACKs:

```
==== l1app [Time:    0Hr  1Min 15Sec ] NumActiveCarrier: 1 NumBbuCores: 4 XranCores: 3
Cell 0  PCI 21  MU 1  100/100 MHz  4T4R  FFT 4096
  PDSCH       30 kbps  retx 0 (0.0%)
         CBs 76  TBs 76  avg MCS 14.1  layers 2.3  RBs/TTI avg 6 of 273  max 43
  PUSCH        8 kbps   (sched 24 kbps)  BLER 65.69%  DTX 0  FEC iter 1/8.4/12  SNR -22.4/5.3/40.2 dB  RSRP -80.8/-64.3/0.0 dBm  TA 30.9
         CBs 35  TBs 30  avg MCS 17.6  layers 1.0  RBs/TTI avg 26 of 273  max 133
  PUCCH  F1 153 (SR 11 DTX 101 ACK 42 NACK 0)  SNR 39.4/42.1/44.7 dB  RSRP -67.9/-65.6/-61.8 dBm
         F2 57 (CRC ok 57 fail 0 DTX 0  avg 11.0 bits)  SNR 32.3/33.9/35.9 dB  RSRP -66.3/-66.2/-66.2 dBm
  PRACH  preambles 1 in 1 of 500 PRACH slots (since start)
==== l1app [Time:    0Hr  1Min 20Sec ] NumActiveCarrier: 1 NumBbuCores: 4 XranCores: 3
Cell 0  PCI 21  MU 1  100/100 MHz  4T4R  FFT 4096
  API errors  DL 1  UL 1  mask 0x4 (SFN/slot check)  last slot 10321
  PDSCH    59.13 Mbps  retx 0 (0.0%)
         CBs 35,545  TBs 594  avg MCS 21.5  layers 3.8  RBs/TTI avg 204 of 273  max 273
  PUSCH        1 kbps   (sched 5 kbps)  BLER 65.02%  DTX 0  FEC iter 1/8.7/12  SNR -13.7/16.5/41.1 dB  RSRP -72.3/-65.9/-62.1 dBm  TA 28.8
         CBs 6  TBs 6  avg MCS 27.0  layers 1.0  RBs/TTI avg 6 of 273  max 6
  PUCCH  F1 352 (SR 2 DTX 233 ACK 116 NACK 1)  SNR 39.0/41.2/44.5 dB  RSRP -67.9/-67.6/-61.8 dBm
         F2 234 (CRC ok 234 fail 0 DTX 0  avg 7.8 bits)  SNR 27.7/32.0/36.7 dB  RSRP -70.7/-68.2/-66.1 dBm
```

The `PUSCH` BLER of 65% in these two intervals is based on only 30 and then 6 transport blocks, so it says little; the
BLER is 0.00% to 0.31% once the uplink carries traffic (below).

**Downlink only.** 1.2 Gbps on 4 layers at MCS 24.4, no retransmission, uplink idle. The `PUCCH` format 2 reports
(CSI and HARQ) are all decoded (2000 of 2000):

```
==== l1app [Time:    0Hr  1Min 30Sec ] NumActiveCarrier: 1 NumBbuCores: 4 XranCores: 3
Cell 0  PCI 21  MU 1  100/100 MHz  4T4R  FFT 4096
  PDSCH  1185.06 Mbps  retx 0 (0.0%)
         CBs 707,049  TBs 7531  avg MCS 24.4  layers 4.0  RBs/TTI avg 271 of 273  max 273
  PUSCH        0 kbps   idle
  PUCCH  F2 2000 (CRC ok 2000 fail 0 DTX 0  avg 4.6 bits)  SNR 5.0/30.1/36.2 dB  RSRP -71.2/-70.3/-66.2 dBm
```

Some intervals of the downlink-only phase show a lower rate (773 to 864 Mbps with about 5,450 transport blocks instead of
7,531): the MAC scheduled fewer transport blocks in those five seconds. The retransmission count stays 0.

**Downlink and uplink.** Both directions at full rate. The complete block, with the fronthaul lines:

```
==== l1app [Time:    0Hr  2Min  0Sec ] NumActiveCarrier: 1 NumBbuCores: 4 XranCores: 3
ORAN FH VF0  Tx 93,212 pps 5,094,905 kbps   Rx 27,210 pps 1,395,993 kbps
  Rx errors (total): u-plane 14 drop 14
  Rx packets total 3,264,042  on time 3,264,042
  Rx pkts/antenna:  PUSCH x4 28,007-28,008   PRACH x4 6,005-6,006
Cell 0  PCI 21  MU 1  100/100 MHz  4T4R  FFT 4096
  PDSCH  1201.42 Mbps  retx 0 (0.0%)
         CBs 716,019  TBs 7531  avg MCS 24.7  layers 4.0  RBs/TTI avg 271 of 273  max 273
  PUSCH   102.86 Mbps   (sched 102.86 Mbps)  BLER 0.00%  DTX 0  FEC iter 2/2.7/10  SNR 30.0/34.0/35.6 dB  RSRP -70.9/-70.3/-63.4 dBm  TA 31.0
         CBs 62,000  TBs 2000  avg MCS 27.0  layers 1.0  RBs/TTI avg 264 of 273  max 266
```

**Uplink only.** 105.6 Mbps at MCS 27 and a few tenths of a percent BLER, downlink at 170 kbps:

```
==== l1app [Time:    0Hr  2Min 45Sec ] NumActiveCarrier: 1 NumBbuCores: 4 XranCores: 3
Cell 0  PCI 21  MU 1  100/100 MHz  4T4R  FFT 4096
  PDSCH      170 kbps  retx 0 (0.0%)
         CBs 156  TBs 156  avg MCS 21.0  layers 3.4  RBs/TTI avg 3 of 273  max 9
  PUSCH   105.60 Mbps   (sched 105.77 Mbps)  BLER 0.15%  DTX 0  FEC iter 1/3.2/12  SNR 29.5/33.8/35.6 dB  RSRP -71.1/-70.4/-63.5 dBm  TA 31.0
         CBs 64,375  TBs 2000  avg MCS 27.0  layers 1.0  RBs/TTI avg 268 of 273  max 273
```

### Interpreting Console and Tracelog Output

| Line | Meaning |
|---|---|
| `==== l1app [Time: ...]` | Time since the L1 started. `NumActiveCarrier` is the number of active cells, `NumBbuCores` the worker cores of the BBU pool (`BbuPoolThreadDefault_*`), `XranCores` the cores used by the fronthaul. |
| `ORAN FH VF0 Tx ... Rx ...` | Fronthaul packets and bit rate on the fronthaul VF. `Tx` is the downlink to the O-RU, `Rx` the uplink from it. A constant `Tx` rate (93,200 packets/s here) means the downlink is sent every slot without gaps. |
| `Rx errors (total): u-plane N drop N` | Printed only when not zero: uplink user-plane packets received with errors and dropped. Here it is 14 from 0:55 and does not grow for the rest of the run. A count that keeps growing means the receive windows (`Ta4`) do not fit the O-RU or the clocks are not synchronized. |
| `Rx packets total ... on time ...` | Uplink fronthaul packets received, and how many arrived inside the receive window (`Ta4_min`/`Ta4_max`). The two numbers should be equal. |
| `Rx pkts/antenna` | Uplink packets per receive antenna (`x4`: four antennas), for PUSCH and PRACH. A range means the antennas differ by a few packets; a large difference means an antenna or its fronthaul stream is missing. |
| `Cell 0 PCI 21 MU 1 ...` | The cell: physical cell ID, numerology (1 is 30 kHz), downlink/uplink bandwidth, antennas and FFT size. |
| `API errors DL n UL n mask ...` | Printed only when the L1 counted faulty messages from the O-DU, with the kind of error (here an SFN/slot check) and the last slot. |
| `PDSCH ... Mbps` | Downlink data rate sent by the L1 in the interval. `retx` is the share of the transport blocks that the MAC sent as HARQ retransmissions; 0 means no retransmission was scheduled. |
| `CBs ... TBs ... avg MCS ... layers ... RBs/TTI` | Code blocks and transport blocks, average MCS, average number of layers (4 is full rank on 4T4R), and the PRBs used per slot out of the 273 of the carrier. The second line under `PUSCH` is the same for the uplink. |
| `PUSCH ... Mbps (sched ...)` | Uplink data rate decoded correctly, and the rate that the MAC scheduled. `idle` when no uplink data is scheduled. |
| `BLER`, `DTX` | Share of uplink transport blocks with a CRC failure, and the number of grants where the L1 detected no transmission from the UE. |
| `FEC iter 1/2.7/12` | LDPC decoder iterations per code block: minimum, average and maximum. The maximum is the `FecDecNumIter` setting; an average close to it means the uplink is at the limit of the decoder. |
| `SNR`, `RSRP`, `TA` | Uplink PUSCH SNR and received power, as minimum/average/maximum over the interval, and the timing advance. |
| `PUCCH F1 n (SR .. DTX .. ACK .. NACK ..)` | PUCCH format 1 occasions in the interval, split into scheduling requests, occasions where nothing was detected (DTX), and HARQ ACKs and NACKs, with the SNR and RSRP (minimum/average/maximum). |
| `PUCCH F2 n (CRC ok .. fail .. DTX .. avg .. bits)` | PUCCH format 2 occasions (CSI and HARQ feedback): the UCI CRC results, occasions with no signal, and the average payload size. A `fail` count that grows means feedback is lost. |
| `PRACH preambles n in m of k PRACH slots (since start)` | Preambles detected since the L1 started, in `m` of the `k` PRACH slots. |

## 10. Troubleshooting

| Message or symptom | Cause and action |
|---|---|
| `this image is built for the ISA '<isa>', which this CPU does not support` | Use the image of a lower ISA, the one `check_platform.sh` recommends (`avx2` runs on any Intel CPU from Haswell on). |
| `no hugetlbfs mount found` / `... is not a hugetlbfs mount` | Mount the huge page directory on the host, and pass the same path with `-H`. |
| `no vfio-pci device found in the L1 configuration` | The VFs named in your XML files are not bound to `vfio-pci`, or the PCIe addresses in the configuration are wrong. |
| `/dev/vfio/vfio not found` | The VFIO device was not passed to the container. Use the provided run script to detect and pass the configured devices. |
| `error: PHYCFG_xxx: element <xxx> found 0 times` | The override names a tag that is not in the file. Add the tag to your own file and use `-c`. |
| The O-DU does not attach, or reports no WLS | `--file-prefix`, `--iova-mode` or `wls_devname` differ from the L1, or the O-DU is not root, or `/var/run/dpdk` is not shared. |
| `Rx errors (total): u-plane` grows on the console | The fronthaul timing windows (`T1a`, `Ta4`) do not fit the O-RU, or PTP is not locked. |
| No fronthaul packets | Wrong `PciBusAddoRu0Vf0` or `oRuRem0Mac0`, VF not bound, or the O-RU is not synchronized. |
| Real-time throttling or missed slots | Cores are shared with other work; check the isolated cores, and run `bin/base_l1_host_setup.sh` again after a reboot. |

## Appendix: Build the Container Image

This appendix is for licensed FlexRAN users who have the FlexRAN source tree, build environment, and required Intel
oneAPI components. Users who already have the published image do not need to perform these steps. The build scripts and
BOM are included in this repository; the licensed FlexRAN source/build tree must be provided separately.

### Build Requirements

Before building, prepare the following for each ISA to be built:

- The FlexRAN source code, with the L1 binaries and SDK for that ISA already built on the build host.
- One FlexRAN tree and environment script per ISA. The environment script must define `WIRELESS_SDK_TARGET_ISA` and
  locate the FlexRAN SDK and Intel oneAPI installation.
- `podman` or `docker`.
- A base image whose glibc is the same as or newer than the glibc on the build host. The default is
  `docker.io/library/ubuntu:26.04`.

The O-DU used at run time must be built with the same DPDK version as `l1app`.

### Source and SDK Layout

The files in this repository are the container build tools and BOM. The FlexRAN source, compiled L1 output, SDK tables,
and Intel oneAPI libraries stay in their original build locations and are not copied into this repository.

For one ISA, pass the root of the already-built FlexRAN tree with `-s <flexran-source-dir>`. Ordinary BOM paths beginning
with `./` are resolved relative to that directory. It must contain at least:

```text
<flexran-source-dir>/
├── env
└── bin/nr5g/gnb/l1/
    ├── l1app
    ├── breadcastbfw8TR_22set.csv
    ├── base/
    │   ├── l1.sh
    │   ├── phycfg_xran.xml
    │   └── xrancfg_sub6.xml
    └── table/common/
```

The environment script selected with `-e` must provide the other build locations:

- `DIR_WIRELESS_SDK`: the SDK root used for `./sdk/${SDK_BUILD}/...` BOM entries;
- `WIRELESS_SDK_TARGET_ISA`: the ISA used for the image tag;
- `CMPLR_ROOT`, `IPPROOT`, and `MKLROOT`: Intel oneAPI and library roots used by the `[library]` BOM entries.

For a directory layout where L1 is under a subdirectory such as `<flexran-source-dir>/l1/bin/...`, set `-s` to that
subdirectory rather than to the repository root. The paths required by the BOM must exist below the selected `-s`
directory, or the BOM must be adjusted to match the actual build output layout.

For multiple ISAs, use one complete build tree per ISA:

```text
<root>/
avx2/env
avx512/env
snc/env
spr/env
gnrd/env
```

`image/build_all.sh -r <root>` uses `<root>/<isa>` as the `-s` directory for each ISA.

### Build Assets

The image build assets are provided directly in this repository:

- [`image/build_image.sh`](image/build_image.sh): builds one ISA image.
- [`image/build_all.sh`](image/build_all.sh): builds multiple ISA images.
- [`image/Containerfile`](image/Containerfile): final image definition.
- [`image/entrypoint.sh`](image/entrypoint.sh): container entrypoint.
- [`bom/BOM_flexran_l1.txt`](bom/BOM_flexran_l1.txt): bill of materials.
- [`bin/`](bin/): host and container operation scripts.
- [`common/isa_profiles.sh`](common/isa_profiles.sh): shared ISA profiles and CPU checks.

The BOM lists the minimum files required to run `l1app` in `[generic]` and `[library]` sections. The build fails when a
BOM entry cannot be resolved. Use `-I` only to warn instead of failing while investigating a missing or obsolete entry.

After an L1 or SDK update, list the SDK tables referenced by `l1app` and verify that every table is represented in the
BOM:

```bash
strings <flexran-l1-sw>/bin/nr5g/gnb/l1/l1app |
  grep -oE 'source/phy/lib_[a-z0-9_]+/[A-Za-z0-9_.]+\.(bin|dat)' |
  sort -u
```

### Prepare the Default Configuration

By default, the build uses the launcher and XML files from the FlexRAN source tree. To bake a different default
configuration into the image, provide a directory containing `phycfg_xran.xml` and `xrancfg_sub6.xml`, then pass it with
`-c <config-dir>`.

### Build One Image

Provide the FlexRAN environment script and the source/build tree explicitly:

```bash
./image/build_image.sh \
  -s <flexran-source-dir> \
  -e <flexran-source-dir>/env
```

The default BOM is `bom/BOM_flexran_l1.txt`. Select a container engine, custom BOM, configuration directory, or image
tag with additional options:

```bash
./image/build_image.sh \
  -s <flexran-source-dir> \
  -e <flexran-source-dir>/env \
  -b ./bom/BOM_flexran_l1.txt \
  -E docker \
  -c <config-dir> \
  -t <name:tag>
```

The `WIRELESS_SDK_TARGET_ISA` in the environment script determines the default tag, for example
`flexran-l1:26.11-avx2`. Use `-n` to stage and validate the build context without building the image:

```bash
./image/build_image.sh \
  -s <flexran-source-dir> \
  -e <flexran-source-dir>/env \
  -n
```

### Build Multiple ISAs

The batch builder expects `<root>/<isa>/env` or `<root>/<isa>/env_<isa>` and uses each environment script's directory as
the source/build tree:

```bash
./image/build_all.sh -r <root>
./image/build_all.sh -r <root> -l avx512,spr -- -E docker
```

### Build Output Checks

The build verifies the FlexRAN environment, expected ISA, BOM entries, SDK tables, and shared-library dependencies before
creating the image. Missing required files or unresolved libraries fail the build. Run the following for all supported
options:

```bash
./image/build_image.sh -h
```
