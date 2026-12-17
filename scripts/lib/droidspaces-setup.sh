#!/usr/bin/env bash
#
# Droidspaces kernel support helpers. Sourced, not executed.
#
# SYSVIPC adds sysvsem/sysvshm to task_struct, which would shift the kABI and
# bootloop the device (stock vendor modules refuse to load). The Droidspaces
# kABI patch moves them into the ANDROID_KABI_RESERVE(6..8) padding instead.
#

DROIDSPACES_KABI_PATCH="droidspaces-sysvipc-kabi-6-7-8.patch"

apply_droidspaces_kabi_patch() {
  local patch_dir="$1"
  local patch_file="${patch_dir}/${DROIDSPACES_KABI_PATCH}"
  local slot

  [[ -f "$patch_file" ]] || {
    echo "::error::Droidspaces kABI patch is missing: ${patch_file}"
    exit 1
  }
  for slot in 6 7 8; do
    grep -qE "^[[:space:]]*ANDROID_KABI_RESERVE\(${slot}\);" include/linux/sched.h || {
      echo "::error::task_struct ANDROID_KABI_RESERVE(${slot}) is not free in include/linux/sched.h; the Droidspaces kABI patch cannot be used on this tree."
      exit 1
    }
  done
  grep -qE '^[[:space:]]*struct sysv_sem[[:space:]]+sysvsem;' include/linux/sched.h || {
    echo "::error::task_struct has no plain sysvsem field; the Droidspaces kABI patch does not match this tree."
    exit 1
  }

  patch -p1 --forward --no-backup-if-mismatch < "$patch_file" || {
    echo "::error::Droidspaces kABI patch did not apply to this kernel source."
    exit 1
  }

  grep -Fq 'ANDROID_KABI_USE(6, struct sysv_sem sysvsem)' include/linux/sched.h || {
    echo "::error::sysvsem was not moved into ANDROID_KABI slot 6 after patching."
    exit 1
  }
  grep -Fq 'struct sysv_shm sysvshm' include/linux/sched.h || {
    echo "::error::sysvshm was not moved into the ANDROID_KABI padding after patching."
    exit 1
  }
  {
    echo "droidspaces_kabi_patch=${DROIDSPACES_KABI_PATCH}"
    grep -n 'ANDROID_KABI_USE(6, struct sysv_sem sysvsem)\|struct sysv_shm sysvshm' include/linux/sched.h
  } | tee droidspaces-source-proof.txt
}

# Vendored from WildKernels/kernel_patches (0001-Return-ghost-task-if-task-is-null...).
# OnePlus/Oppo's own kernel security module (oplus_bsp_midas) looks up PIDs of
# processes it's watching; a Droidspaces container's processes can live
# outside the PID namespace midas expects, so find_task_by_vpid() returns
# NULL for them. This makes midas get a harmless placeholder task instead of
# NULL specifically when midas itself is the caller, everyone else still gets
# NULL as before. This is Droidspaces-specific (gated on DROIDSPACES=1); it
# can only be meaningfully exercised by actually running a Droidspaces
# container on-device, which this sandbox cannot do, so treat the first real
# build with Droidspaces enabled as the real test of this one.
DROIDSPACES_GHOST_TASK_PATCH="droidspaces-ghost-task-midas.patch"

apply_droidspaces_ghost_task_fix() {
  local patch_dir="$1"
  local patch_file="${patch_dir}/${DROIDSPACES_GHOST_TASK_PATCH}"

  [[ "${DROIDSPACES:-0}" == 1 ]] || return 0

  test -f "$patch_file" || {
    echo "::error::Droidspaces ghost-task patch is missing: ${patch_file}"
    exit 1
  }
  patch -p1 --forward --no-backup-if-mismatch < "$patch_file" || {
    echo "::error::Droidspaces ghost-task patch did not apply to this kernel source."
    exit 1
  }

  grep -Fq 'init_ghost_task' kernel/pid.c || {
    echo "::error::init_ghost_task is not present in kernel/pid.c after patching."
    exit 1
  }
  grep -Fq 'oplus_bsp_midas' kernel/pid.c || {
    echo "::error::oplus_bsp_midas check is not present in kernel/pid.c after patching."
    exit 1
  }
  echo "[+] Applied Droidspaces ghost-task fix for oplus_bsp_midas."
}

# Droidspaces spins up extra pseudo-filesystem instances (devtmpfs, mqueue)
# per container, which consume anonymous device numbers from the same pool
# every other stock Android subsystem expects to stay low/boot-time-ordered.
# This keeps Droidspaces' own anon devices in a separate high range
# (2048-4095) instead of disturbing that stock numbering. Same gating and
# verification-cannot-replace-a-real-device caveat as the ghost-task fix
# above: this can only be meaningfully exercised by running a Droidspaces
# container on-device.
DROIDSPACES_ANON_DEV_ORDER_PATCH="droidspaces-anon-dev-order.patch"

apply_droidspaces_anon_dev_order_fix() {
  local patch_dir="$1"
  local patch_file="${patch_dir}/${DROIDSPACES_ANON_DEV_ORDER_PATCH}"

  [[ "${DROIDSPACES:-0}" == 1 ]] || return 0

  test -f "$patch_file" || {
    echo "::error::Droidspaces anon-dev-order patch is missing: ${patch_file}"
    exit 1
  }
  patch -p1 --forward --no-backup-if-mismatch < "$patch_file" || {
    echo "::error::Droidspaces anon-dev-order patch did not apply to this kernel source."
    exit 1
  }

  grep -Fq 'FS_ANON_DEV_HIGH' include/linux/fs.h || {
    echo "::error::FS_ANON_DEV_HIGH is not present in include/linux/fs.h after patching."
    exit 1
  }
  grep -Fq 'get_anon_bdev_high' fs/super.c || {
    echo "::error::get_anon_bdev_high is not present in fs/super.c after patching."
    exit 1
  }
  echo "[+] Applied Droidspaces anon-dev-order fix (keeps stock pseudo-fs device numbering)."
}

droidspaces_config_keys() {
  local fragment="${DROIDSPACES_CONFIG_DIR:?}/droidspaces.config"
  [[ -f "$fragment" ]] || {
    echo "::error::Missing Droidspaces config fragment: ${fragment}" >&2
    return 1
  }
  sed -e 's/[[:space:]]*#.*$//' -e '/^[[:space:]]*$/d' -e 's/=y[[:space:]]*$//' "$fragment"
}

apply_droidspaces_config() {
  local config_file="$1"
  local key

  [[ "${DROIDSPACES:-0}" == 1 ]] || return 0
  while IFS= read -r key; do
    enable_config_values "$config_file" "$key"
  done < <(droidspaces_config_keys)
}

verify_droidspaces_config() {
  local config_file="$1"
  local proof_file="$2"
  local key
  local required="CONFIG_SYSVIPC CONFIG_POSIX_MQUEUE CONFIG_IPC_NS CONFIG_PID_NS CONFIG_DEVTMPFS"

  [[ "${DROIDSPACES:-0}" == 1 ]] || return 0

  echo "Droidspaces kernel options in the final .config" > "$proof_file"
  for key in $required; do
    require_config_enabled "$config_file" "$key"
    echo "kept ${key}" >> "$proof_file"
  done
  while IFS= read -r key; do
    case " $required " in *" $key "*) continue ;; esac
    if grep -q "^${key}=y$" "$config_file"; then
      echo "kept ${key}" >> "$proof_file"
    else
      echo "dropped ${key}" >> "$proof_file"
      echo "::warning::Droidspaces option dropped by Kconfig: ${key}"
    fi
  done < <(droidspaces_config_keys)

  # These resize scheduler/cgroup structures; no padding trick covers them.
  for key in CONFIG_CFS_BANDWIDTH CONFIG_CGROUP_PIDS; do
    if grep -q "^${key}=y$" "$config_file"; then
      echo "::error::${key} is enabled; it changes the kABI and bootloops devices that keep stock vendor modules."
      exit 1
    fi
    echo "kabi-guard ${key} is off" >> "$proof_file"
  done
}
