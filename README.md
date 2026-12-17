# x86/hyperv: a Hyper-V guest loses its emulated VT-d (Linux 7.4)

Since commit 2690d4156b51 ("iommu/hyperv: Add para-virtualized IOMMU support for Hyper-V guest", v7.4-rc1),
`hyperv_init()` sets `x86_init.iommu.iommu_init = hv_iommu_init` unconditionally. `hyperv_init()` runs as
`x86_platform.apic_post_init`, after `pci_iommu_alloc()` has already pointed that hook at the driver of the IOMMU that
firmware describes (`intel_iommu_init`, `amd_iommu_init` or `gart_iommu_init`). The hook is overwritten, and
`hv_iommu_init()` fails (with `-ENODEV`) when Hyper-V offers no IOMMU of its own or another one was detected. The real
driver's init never runs.

The effect, for a guest that detects Hyper-V and has an emulated VT-d (for example QEMU/KVM with Hyper-V
enlightenments, `kvm=off` and `-device intel-iommu`):

- with DMA remapping on, no IOMMU groups and no `/sys/class/iommu/dmar*`: vfio-pci cannot take any device
  (`probe ... failed with error -22`). Interrupt remapping, set up earlier, still works.
- with DMA remapping off (`intel_iommu=off`, or `CONFIG_INTEL_IOMMU_DEFAULT_ON=n`), `intel_iommu_init()` no longer
  switches off IOMMUs that a previous kernel left enabled across kexec.

A guest that detects KVM (the default when the KVM signature is not hidden) is not affected: `hyperv_init()` does not
run there.

This repository holds the fix ([`fix.patch`](fix.patch)), the reproducer ([`repro.sh`](repro.sh)), the build script
([`build.sh`](build.sh)) and a GitHub Actions workflow ([`.github/workflows/repro.yml`](.github/workflows/repro.yml))
that runs both on a mainline commit. Everything can be re-run from here.

**Status:** unfixed in mainline (checked at v7.4-rc7-120, `426c963dc351`, on 2026-12-17), in `hyperv-next` and in
`hyperv-fixes`. The patch has not been sent yet.

## Which kernels

| Kernel | Has the bug? |
|---|---|
| v7.4-rc1 to mainline head | yes, with `CONFIG_HYPERV_PVIOMMU=y` (the default when `CONFIG_HYPERV=y`) |
| v7.3 and older | no (no 2690d4156b51) |

## The fix

Keep the previous hook and call it whenever `hv_iommu_init()` fails, putting `iommu_detected` back as it was:

```c
static int __init hv_iommu_init_or_old(void)
{
	int detected = iommu_detected;

	if (!hv_iommu_init())
		return 0;
	iommu_detected = detected;
	return old_iommu_init();
}
...
	old_iommu_init = x86_init.iommu.iommu_init;
	x86_init.iommu.iommu_init = hv_iommu_init_or_old;
```

That covers every way Hyper-V's IOMMU can fail to come up: it is absent or unusable, another IOMMU was detected first,
the capability hypercall fails with a status other than "invalid hypercall code", or the init fails after claiming
`iommu_detected`. When firmware describes no IOMMU, the previous hook is `iommu_init_noop()`, so a guest using Hyper-V's
own pvIOMMU sees no change.

Two earlier versions of the fix chose differently. One chose by `iommu_detected` alone, which misses the
`intel_iommu=off` case: `detect_intel_iommu()` sets the hook but leaves `iommu_detected` at 0 when DMA remapping is off.
The other fell back only on `-ENODEV`, which misses a failing hypercall and a partway failure. `repro.sh` checks the
`intel_iommu=off` case.

## How it was found

An out-of-tree KVM series runs a Linux guest that detects Hyper-V, with an emulated VT-d and an NVMe it hands to
vfio-pci. After a rebase from v7.2 onto v7.4-rc7, vfio-pci could no longer bind the NVMe, and the guest printed no
`DMAR:` DMA-remapping lines. Reading the v7.3..v7.4-rc7 changes to the x86 IOMMU init hooks led to
2690d4156b51.

## The reproducer: repro.sh

```sh
./build.sh <mainline sha> /path/to/work out   # out/bzImage-base and out/bzImage-fix
./repro.sh results out/bzImage-base out/bzImage-fix
```

`repro.sh` boots each kernel under QEMU/KVM (`-machine q35,kernel-irqchip=split`,
`-device intel-iommu,intremap=on,caching-mode=on`) four times: with `intel_iommu=on` and `intel_iommu=off`, each with
`-cpu host,hv-relaxed,hv-vpindex,hv-time,hv-synic` (the guest detects KVM) and with `kvm=off` added (the guest detects
Hyper-V). A busybox initramfs prints the number of IOMMU groups, the entries in `/sys/class/iommu`, and whether
`/sys/kernel/debug/iommu/intel` exists (`intel_iommu_init()` creates it whether or not DMA remapping is on, with
`CONFIG_INTEL_IOMMU_DEBUGFS=y`), then powers off.

A kernel passes when the `kvm=off` boots report the same as the KVM boots. The KVM boots must show the VT-d debugfs
directory, and with `intel_iommu=on` IOMMU groups too; otherwise the setup is wrong and the run is an error rather than
a result. Exit status 0 means all kernels
passed, 1 that one failed, 2 an error.

It needs `qemu-system-x86_64`, a writable `/dev/kvm` and a static busybox (`busybox-static` on Debian and Ubuntu).
Nested KVM is not needed: the guest is a single level.

`build.sh` configures `x86_64_defconfig` + `kvm_guest.config` with `CONFIG_HYPERV`, `CONFIG_HYPERV_PVIOMMU`,
`CONFIG_INTEL_IOMMU`, `CONFIG_IRQ_REMAP`, `CONFIG_DEBUG_FS` and `CONFIG_INTEL_IOMMU_DEBUGFS` built in, and builds the commit as is and with
`fix.patch`.

## Results

The workflow runs on every push to `main` and on demand (Actions → "Reproduce on mainline" → Run workflow, optionally
with a commit). It passes when the unpatched kernel fails and the fixed kernel passes.

### 2026-12-17, mainline `426c963dc351` (v7.4-rc7-120)

GitHub-hosted runner: AMD EPYC 7763, QEMU 8.2.2 with KVM
([run](https://github.com/robster7674/hyperv-iommu-init-hook/actions/runs/50151706288), with the final fix;
[run](https://github.com/robster7674/hyperv-iommu-init-hook/actions/runs/50146374375) with the `-ENODEV`-only version gave the same table).

| Kernel | `intel_iommu=` | Guest detects KVM | Guest detects Hyper-V (`kvm=off`) | Result |
|---|---|---|---|---|
| unpatched | on | 4 groups, `dmar0`, VT-d debugfs | 0 groups, no `dmar0`, no VT-d debugfs | FAIL |
| unpatched | off | 0 groups, VT-d debugfs | 0 groups, no VT-d debugfs | FAIL |
| `fix.patch` | on | 4 groups, `dmar0`, VT-d debugfs | 4 groups, `dmar0`, VT-d debugfs | PASS |
| `fix.patch` | off | 0 groups, VT-d debugfs | 0 groups, VT-d debugfs | PASS |

With `intel_iommu=off` the VT-d debugfs directory shows that `intel_iommu_init()` ran; without the fix it does not run.
