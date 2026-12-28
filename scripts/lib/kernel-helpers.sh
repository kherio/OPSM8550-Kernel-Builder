#!/usr/bin/env bash
#
# Shared helper functions used by the kernel build pipeline.
# This file is sourced, not executed.
#

# ---- Small utilities ---------------------------------------------------------

ensure_line_in_file() {
  local file="$1"
  local line="$2"
  grep -qxF "$line" "$file" || printf '%s\n' "$line" >> "$file"
}

insert_line_before_first_match() {
  local file="$1"
  local match_line="$2"
  local insert_line="$3"
  local tmp_file

  grep -qxF "$insert_line" "$file" && return 0

  tmp_file="$(mktemp)"
  awk -v match_line="$match_line" -v insert_line="$insert_line" '
    !inserted && $0 == match_line {
      print insert_line
      inserted = 1
    }
    { print }
    END {
      if (!inserted) {
        print insert_line
      }
    }
  ' "$file" > "$tmp_file"
  mv "$tmp_file" "$file"
}

insert_block_before_first_match() {
  local file="$1"
  local match_line="$2"
  local block="$3"
  local marker="$4"
  local tmp_file

  grep -Fq "$marker" "$file" && return 0

  tmp_file="$(mktemp)"
  awk -v match_line="$match_line" -v block="$block" '
    !inserted && $0 == match_line {
      print block
      inserted = 1
    }
    { print }
    END {
      if (!inserted) {
        exit 1
      }
    }
  ' "$file" > "$tmp_file" || {
    rm -f "$tmp_file"
    return 1
  }
  mv "$tmp_file" "$file"
}

detect_kernelsu_driver_dir() {
  if test -d "common/drivers"; then
    echo "common/drivers"
  elif test -d "drivers"; then
    echo "drivers"
  else
    return 1
  fi
}

detect_extract_cert_source() {
  local source_file
  for source_file in certs/extract-cert.c scripts/extract-cert.c; do
    if [[ -f "$source_file" ]]; then
      echo "$source_file"
      return 0
    fi
  done
  return 1
}

# Repair a stable-backport merge regression where key_pass was guarded as if
# the OpenSSL provider implementation were present, while the older ENGINE
# implementation still referenced it unconditionally. Keep this deliberately
# pattern-gated so newer extract-cert implementations remain untouched.
repair_extract_cert_key_pass_guard() {
  local source_file="${1:-certs/extract-cert.c}"
  local tmp_file

  [[ -f "$source_file" ]] || return 0
  grep -Fq 'ENGINE_ctrl_cmd_string(e, "PIN", key_pass, 0)' "$source_file" || return 0
  grep -Fq '#ifdef USE_PKCS11_ENGINE' "$source_file" || return 0
  grep -Fq '#ifndef OPENSSL_IS_BORINGSSL' "$source_file" || return 0

  # Provider-aware versions legitimately scope key_pass to the ENGINE path.
  if grep -Fq 'USE_PKCS11_PROVIDER' "$source_file"; then
    return 0
  fi

  tmp_file="$(mktemp)"
  if ! awk '
    $0 == "#ifdef USE_PKCS11_ENGINE" {
      if ((getline guarded_line) <= 0 || (getline endif_line) <= 0) {
        exit 1
      }
      if (endif_line == "#endif" &&
          (guarded_line == "static const char *key_pass;" ||
           guarded_line ~ /^[[:space:]]*key_pass = getenv\("KBUILD_SIGN_PIN"\);$/)) {
        print guarded_line
        repaired++
        next
      }
      print $0
      print guarded_line
      print endif_line
      next
    }
    { print }
    END {
      if (repaired != 2) {
        exit 1
      }
    }
  ' "$source_file" > "$tmp_file"; then
    rm -f "$tmp_file"
    echo "::error::Recognized the extract-cert key_pass regression, but its guarded blocks did not match the expected form."
    return 1
  fi

  chmod --reference="$source_file" "$tmp_file"
  mv "$tmp_file" "$source_file"

  if [[ "$(grep -Fc 'static const char *key_pass;' "$source_file")" -ne 1 ]] ||
     [[ "$(grep -Fc 'key_pass = getenv("KBUILD_SIGN_PIN");' "$source_file")" -ne 1 ]]; then
    echo "::error::extract-cert key_pass compatibility repair did not produce the expected source."
    return 1
  fi

  echo "[+] Repaired the legacy extract-cert key_pass guard regression."
}

kernelsu_kconfig_source_path() {
  local driver_dir="$1"
  echo "${driver_dir}/kernelsu/Kconfig"
}

# ---- defconfig / .config manipulation ---------------------------------------

set_config_value() {
  local config_file="$1"
  local key="$2"
  local value="$3"

  if [[ "$value" == "n" ]]; then
    if grep -q "^${key}=" "$config_file"; then
      sed -i "s|^${key}=.*|# ${key} is not set|" "$config_file"
    elif grep -q "^# ${key} is not set$" "$config_file"; then
      :
    else
      echo "# ${key} is not set" >> "$config_file"
    fi
  else
    if grep -q "^${key}=" "$config_file"; then
      sed -i "s|^${key}=.*|${key}=${value}|" "$config_file"
    elif grep -q "^# ${key} is not set$" "$config_file"; then
      sed -i "s|^# ${key} is not set$|${key}=${value}|" "$config_file"
    else
      echo "${key}=${value}" >> "$config_file"
    fi
  fi
}

enable_config_values() {
  local config_file="$1"
  shift
  local key
  for key in "$@"; do
    set_config_value "$config_file" "$key" y
  done
}

disable_config_values() {
  local config_file="$1"
  shift
  local key
  for key in "$@"; do
    set_config_value "$config_file" "$key" n
  done
}

enable_susfs_configs() {
  local config_file="$1"
  enable_config_values "$config_file" \
    CONFIG_KSU_SUSFS \
    CONFIG_KSU_SUSFS_SUS_PATH \
    CONFIG_KSU_SUSFS_SUS_MOUNT \
    CONFIG_KSU_SUSFS_SUS_KSTAT \
    CONFIG_KSU_SUSFS_SUS_MAP \
    CONFIG_KSU_SUSFS_SPOOF_UNAME \
    CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG \
    CONFIG_KSU_SUSFS_OPEN_REDIRECT
  if [[ "${SUSFS_LOGGING:-1}" == 0 ]]; then
    disable_config_values "$config_file" CONFIG_KSU_SUSFS_ENABLE_LOG
  else
    enable_config_values "$config_file" CONFIG_KSU_SUSFS_ENABLE_LOG
  fi
  if [[ "$KSU_TYPE" == SukiSU-Ultra-with-susfs* ]]; then
    enable_config_values "$config_file" CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS
  else
    disable_config_values "$config_file" CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS
  fi
}

enable_ksu_common_configs() {
  local config_file="$1"
  enable_config_values "$config_file" CONFIG_TMPFS_XATTR
}

write_kernel_scmversion() {
  local kernel_commit="$1"
  local destination="${2:-.scmversion}"

  [[ "$kernel_commit" =~ ^[0-9a-fA-F]{40}$ ]] || {
    echo "::error::Cannot derive kernel release suffix from invalid commit: ${kernel_commit}"
    return 1
  }

  printf '%s\n' "-g${kernel_commit:0:12}" > "$destination"
}

verify_kernel_release_identity() {
  local kernel_release="$1"
  local kernel_commit="$2"
  local expected_suffix="-g${kernel_commit:0:12}"

  [[ "$kernel_release" == *"$expected_suffix" ]] || {
    echo "::error::Kernel release '${kernel_release}' does not end with source identity '${expected_suffix}'."
    return 1
  }
}

# crDroid's own gki_defconfig ships CONFIG_LTO_CLANG_FULL=y. Full LTO's own
# Kconfig help text warns it "can use a large amount of RAM, and may take
# much longer than the ThinLTO option" during the final link -- which is
# exactly the resource-hungry single-threaded step this pipeline has had to
# build a 32 GB swapfile around. ThinLTO parallelizes that link and keeps
# peak memory far lower, at a negligible runtime cost; upstream's own text
# says "If unsure, say Y". A real OnePlus 11 release kernel for this exact
# device (EmberHeart) already ships CONFIG_LTO_CLANG_THIN=y instead of Full,
# so this isn't an unproven swap. Left out of the "No root changes" preset so
# that preset still means exactly what it says -- a config untouched beyond
# what KSU_TYPE requires -- but applied to every build that already asks for
# a root solution, since those get no such byte-for-byte guarantee anyway.
apply_thin_lto_config() {
  local config_file="$1"

  [[ "$KSU_TYPE" != "None" ]] || return 0
  disable_config_values "$config_file" CONFIG_LTO_CLANG_FULL
  enable_config_values "$config_file" CONFIG_LTO_CLANG_THIN
}

# This gki_defconfig already builds MGLRU in (CONFIG_LRU_GEN=y) but leaves it
# switched off at boot; CONFIG_LRU_GEN_ENABLED just flips the runtime default
# on. Config-only, no struct layout change, so no vendor-module ABI impact.
# Left out of the "No root changes" preset for the same reason as ThinLTO
# above: that preset means a config untouched beyond what KSU_TYPE requires.
apply_mglru_config() {
  local config_file="$1"

  [[ "$KSU_TYPE" != "None" ]] || return 0
  enable_config_values "$config_file" CONFIG_LRU_GEN_ENABLED
}

# Builds BBR in and makes it the default congestion control. The default queue
# discipline is left alone: BBR paces internally, and fq stays available.
apply_tcp_bbr_config() {
  local config_file="$1"

  [[ "${TCP_BBR:-0}" == 1 ]] || return 0
  enable_config_values "$config_file" CONFIG_TCP_CONG_ADVANCED CONFIG_TCP_CONG_BBR CONFIG_NET_SCH_FQ CONFIG_DEFAULT_BBR
  disable_config_values "$config_file" CONFIG_DEFAULT_CUBIC CONFIG_DEFAULT_RENO
}

# Same, but for the backported BBRv3 + TCP PLB (bbr3-plb-android13-5.15.patch,
# applied earlier by apply_bbr3_backport()). BBRv3 paces internally too, so fq
# stays available the same way plain BBR leaves it.
apply_tcp_bbr3_config() {
  local config_file="$1"

  [[ "${TCP_BBR3:-0}" == 1 ]] || return 0
  enable_config_values "$config_file" CONFIG_TCP_CONG_ADVANCED CONFIG_TCP_CONG_BBR3 CONFIG_NET_SCH_FQ CONFIG_DEFAULT_BBR3
  disable_config_values "$config_file" CONFIG_DEFAULT_CUBIC CONFIG_DEFAULT_RENO
}

# Batches non-urgent RCU callbacks and flushes them after a delay, memory
# pressure, or a long enough backlog, instead of invoking them right away.
# Lets the CPU stay idle longer between kernel housekeeping wake-ups. Needs
# CONFIG_RCU_NOCB_CPU (offloads callbacks to a kthread in the first place).
# The lazy delays only apply to CPUs whose callbacks are offloaded, i.e. those
# listed in the rcu_nocbs= boot parameter. This 5.15 kernel has no
# RCU_NOCB_CPU_DEFAULT_ALL symbol, so offloading has to come from the cmdline.
# RCU_LAZY_DEFAULT_OFF is intentionally left disabled so laziness is active
# immediately after boot, with no runtime toggle required.
apply_lazy_rcu_config() {
  local config_file="$1"

  [[ "${LAZY_RCU:-0}" == 1 ]] || return 0
  enable_config_values "$config_file" CONFIG_RCU_NOCB_CPU CONFIG_RCU_LAZY
  disable_config_values "$config_file" CONFIG_RCU_LAZY_DEFAULT_OFF
}

# Makes per-cpu workqueues unbound by default (workqueue.power_efficient=1),
# trading a small amount of performance overhead for lower power use: per-cpu
# workqueues were observed to contribute significantly to power consumption by
# waking cores that would otherwise stay idle. Off by default upstream and in
# every kernel we've compared against (crDroid's own gki_defconfig, and a
# built EmberHeart_OnePlus11 release), so nobody else is relying on the
# per-cpu-only behavior for this device either.
apply_wq_power_efficient_config() {
  local config_file="$1"

  [[ "${WQ_POWER_EFFICIENT:-0}" == 1 ]] || return 0
  enable_config_values "$config_file" CONFIG_WQ_POWER_EFFICIENT_DEFAULT
}

# KFENCE (a sampling heap-bug detector) arms a timer every
# CONFIG_KFENCE_SAMPLE_INTERVAL ms, which wakes idle CPUs; Google briefly
# disabled it in GKI for an idle-power regression. An interval of 0 keeps the
# code compiled (no ABI change) but leaves KFENCE off unless a kfence.sample_interval
# boot parameter turns it on again.
apply_kfence_off_config() {
  local config_file="$1"

  [[ "${KFENCE_OFF:-0}" == 1 ]] || return 0
  set_config_value "$config_file" CONFIG_KFENCE_SAMPLE_INTERVAL 0
}

# Compiles in ADIOS (WildKernels' wildkernels-adios-ioscheduler.patch,
# upstream block/adios.c), an alternative MQ I/O scheduler, but does NOT make
# it the system default -- this device's single-queue UFS already defaults
# to mq-deadline (see elevator_get_default() in block/elevator.c), and that
# stays the default here. ADIOS is only made selectable at runtime via
# `echo adios > /sys/block/<dev>/queue/scheduler`, no rebuild needed to try
# it or go back. Not field-tested on this device; it's a bigger, newer
# (marked 4.0.0-rc1) piece of code than a tunable, hence opt-in and
# non-default rather than a straight replacement.
apply_adios_ioscheduler_config() {
  local config_file="$1"

  [[ "${IO_SCHEDULER_ADIOS:-0}" == 1 ]] || return 0
  enable_config_values "$config_file" CONFIG_MQ_IOSCHED_ADIOS
  disable_config_values "$config_file" CONFIG_MQ_IOSCHED_DEFAULT_ADIOS
}

# NetHunter support: USB gadget functions the stock config lacks (RNDIS, OBEX,
# ECM subset) plus leaf drivers for USB serial, Bluetooth, Ethernet, NFC, CAN
# and RTL-SDR adapters. Core options must survive olddefconfig; optional ones
# are reported when Kconfig drops them. cfg80211/mac80211 are modules on these
# kernels and are deliberately left alone, as are options that change core
# struct layouts (SYSVIPC, netfilter): they would break the ROM's module CRCs.
nethunter_fragment_keys() {
  local fragment="$1"

  [[ -f "$fragment" ]] || {
    echo "::error::Missing NetHunter config fragment: ${fragment}" >&2
    return 1
  }
  sed -e 's/[[:space:]]*#.*$//' -e '/^[[:space:]]*$/d' -e 's/=y[[:space:]]*$//' "$fragment"
}

apply_nethunter_config() {
  local config_file="$1"
  local config_dir="${NETHUNTER_CONFIG_DIR:-}"
  local key

  [[ "${NETHUNTER:-0}" == 1 ]] || return 0
  [[ -d "$config_dir" ]] || {
    echo "::error::NETHUNTER_CONFIG_DIR is not set to a directory." >&2
    return 1
  }
  nethunter_fragment_keys "${config_dir}/nethunter-core.config" > /dev/null
  nethunter_fragment_keys "${config_dir}/nethunter-optional.config" > /dev/null
  while IFS= read -r key; do
    enable_config_values "$config_file" "$key"
  done < <(nethunter_fragment_keys "${config_dir}/nethunter-core.config"; nethunter_fragment_keys "${config_dir}/nethunter-optional.config")
}

verify_nethunter_config() {
  local config_file="$1"
  local proof_file="$2"
  local config_dir="${NETHUNTER_CONFIG_DIR:-}"
  local key
  local dropped=""

  [[ "${NETHUNTER:-0}" == 1 ]] || return 0

  {
    echo "NetHunter kernel options in the final .config"
    echo "[core: required]"
  } > "$proof_file"
  while IFS= read -r key; do
    require_config_enabled "$config_file" "$key"
    echo "kept ${key}" >> "$proof_file"
  done < <(nethunter_fragment_keys "${config_dir}/nethunter-core.config")

  echo "[optional: best effort]" >> "$proof_file"
  while IFS= read -r key; do
    if grep -q "^${key}=y$" "$config_file"; then
      echo "kept ${key}" >> "$proof_file"
    else
      echo "dropped ${key}" >> "$proof_file"
      dropped="${dropped} ${key}"
    fi
  done < <(nethunter_fragment_keys "${config_dir}/nethunter-optional.config")

  {
    echo "[left untouched on purpose]"
    grep -E '^(CONFIG_CFG80211|CONFIG_MAC80211|CONFIG_SYSVIPC|CONFIG_USB_CONFIGFS_F_HID)=' "$config_file" || true
  } >> "$proof_file"

  if [[ -n "$dropped" ]]; then
    echo "::warning::NetHunter optional options dropped by Kconfig:${dropped}"
  fi
}

apply_variant_configs() {
  local config_file="$1"

  apply_thin_lto_config "$config_file"
  apply_mglru_config "$config_file"
  apply_tcp_bbr_config "$config_file"
  apply_tcp_bbr3_config "$config_file"
  apply_lazy_rcu_config "$config_file"
  apply_wq_power_efficient_config "$config_file"
  apply_kfence_off_config "$config_file"
  apply_adios_ioscheduler_config "$config_file"
  apply_nethunter_config "$config_file"
  apply_droidspaces_config "$config_file"
  apply_bbg_config "$config_file"

  if [[ "$KSU_TYPE" == *susfs* ]]; then
    enable_susfs_configs "$config_file"
  fi

  if [[ "$KSU_TYPE" != "None" ]]; then
    enable_ksu_common_configs "$config_file"
  fi

  if [[ "$KSU_TYPE" == FinaSU* ]]; then
    # Built-in FinaSU resolves data symbols and requires KALLSYMS_ALL.
    # FinaSU's Kconfig requires KPROBES and built-in EXT4.
    enable_config_values "$config_file" CONFIG_KSU CONFIG_KPROBES CONFIG_EXT4_FS CONFIG_KALLSYMS CONFIG_KALLSYMS_ALL CONFIG_KSU_DYNAMIC_MANAGER
    disable_config_values "$config_file" CONFIG_KSU_DISABLE_MANAGER CONFIG_KSU_DISABLE_POLICY
    if [[ "$KSU_TYPE" == FinaSU-with-susfs* ]]; then
      # SUSFS rides on the default Tracepoint backend (no Inline hook sites).
      enable_config_values "$config_file" CONFIG_KSU_HOOK_TRACEPOINT
      disable_config_values "$config_file" CONFIG_KSU_HOOK_SUSFS_INLINE
    else
      # Plain FinaSU: its SUSFS layer needs the kernel-side patch set.
      disable_config_values "$config_file" CONFIG_KSU_SUSFS
    fi
  fi

  if [[ "$KSU_TYPE" == *nomount* ]]; then
    enable_config_values "$config_file" CONFIG_KEYS CONFIG_NOMOUNT
  fi

  if [[ "$KSU_TYPE" == *zeromount* ]]; then
    enable_config_values "$config_file" CONFIG_ZEROMOUNT
  fi

  if [[ "$KSU_TYPE" == *KPM* ]]; then
    enable_config_values "$config_file" CONFIG_KPM CONFIG_KALLSYMS CONFIG_KALLSYMS_ALL
  fi

}

require_config_enabled() {
  local config_file="$1"
  local key="$2"

  if ! grep -q "^${key}=y$" "$config_file"; then
    echo "::error::Expected ${key}=y in ${config_file}, but it was not enabled."
    grep -n "${key}" "$config_file" || true
    exit 1
  fi
}

require_config_disabled() {
  local config_file="$1"
  local key="$2"

  if grep -q "^${key}=y$" "$config_file"; then
    echo "::error::Expected ${key} to stay disabled in ${config_file}, but it is enabled."
    grep -n "${key}" "$config_file" || true
    exit 1
  fi
}

# Applies the ptrace message leak fix and the Unicode normalisation bypass fix
# (both from WildKernels/kernel_patches, GPL-2.0, vendored in scripts/patches).
# They target kernels older than 6.1 / 5.16 and fail the build if they do not apply.
apply_root_hiding_fixes() {
  local patch_dir="$1"
  local patch_file

  for patch_file in gki_ptrace.patch unicode_bypass_fix.patch; do
    test -f "${patch_dir}/${patch_file}" || {
      echo "::error::Root hiding patch ${patch_file} is missing from ${patch_dir}."
      exit 1
    }
    patch -p1 --forward --no-backup-if-mismatch < "${patch_dir}/${patch_file}" || {
      echo "::error::Root hiding patch ${patch_file} did not apply to this kernel source."
      exit 1
    }
  done

  grep -Fq 'void ptrace_notify(int exit_code, unsigned long message)' kernel/signal.c || {
    echo "::error::ptrace fix is not present in kernel/signal.c after patching."
    exit 1
  }
  grep -Fq 'Check if the decomposition result is empty' fs/unicode/utf8-norm.c || {
    echo "::error::Unicode fix is not present in fs/unicode/utf8-norm.c after patching."
    exit 1
  }
  echo "[+] Applied root hiding fixes (ptrace message leak, Unicode path bypass)."
}

# Three small, self-contained mainline backports (verified against this exact
# kernel's own pinned commit, so they apply cleanly): avoid an unconditional
# per-write wakeup on pipes unless an EPOLLET consumer actually needs it,
# compute psi's state mask in one pass instead of one switch per state, and
# stop setting PG_readahead when readahead already reached EOF (which only
# ever triggered a pointless async readahead). None of them touch a struct
# pinned in android/abi_gki_aarch64.xml, so there is no vendor-module ABI
# impact; applied unconditionally since all three are strict wins with no
# behavior anyone would want to opt out of.
apply_rkbkosp_backports() {
  local patch_dir="$1"
  local patch_file

  for patch_file in rkbkosp-pipe-epollet-wakeup.patch rkbkosp-psi-state-mask.patch rkbkosp-readahead-no-pg-readahead-on-eof.patch; do
    test -f "${patch_dir}/${patch_file}" || {
      echo "::error::Backport patch ${patch_file} is missing from ${patch_dir}."
      exit 1
    }
    patch -p1 --forward --no-backup-if-mismatch < "${patch_dir}/${patch_file}" || {
      echo "::error::Backport patch ${patch_file} did not apply to this kernel source."
      exit 1
    }
  done

  grep -Fq 'wait->_key & EPOLLET' fs/pipe.c || {
    echo "::error::pipe EPOLLET-wakeup backport is not present in fs/pipe.c after patching."
    exit 1
  }
  grep -Fq 'test_states' kernel/sched/psi.c || {
    echo "::error::psi state-mask backport is not present in kernel/sched/psi.c after patching."
    exit 1
  }
  grep -Fq "don't set a readahead marker" mm/readahead.c || {
    echo "::error::readahead EOF backport is not present in mm/readahead.c after patching."
    exit 1
  }
  echo "[+] Applied rkbkosp backports (pipe EPOLLET wakeup, psi state mask, readahead EOF)."
}

# Backports BBRv3 + TCP PLB (vendored from WildKernels/kernel_patches, with
# one local context fix -- see bbr3-plb-android13-5.15.patch.source). Only
# called when TCP_BBR3=1, since it touches a dozen core TCP files and there's
# no reason to pay that risk on a build that isn't asking for it.
apply_bbr3_backport() {
  local patch_dir="$1"
  local patch_file="bbr3-plb-android13-5.15.patch"

  test -f "${patch_dir}/${patch_file}" || {
    echo "::error::BBRv3 backport patch ${patch_file} is missing from ${patch_dir}."
    exit 1
  }
  patch -p1 --forward --no-backup-if-mismatch < "${patch_dir}/${patch_file}" || {
    echo "::error::BBRv3 backport patch did not apply to this kernel source."
    exit 1
  }

  grep -Fq 'config TCP_CONG_BBR3' net/ipv4/Kconfig || {
    echo "::error::CONFIG_TCP_CONG_BBR3 is not present in net/ipv4/Kconfig after patching."
    exit 1
  }
  test -f net/ipv4/tcp_bbr3.c || {
    echo "::error::net/ipv4/tcp_bbr3.c is missing after patching."
    exit 1
  }
  test -f net/ipv4/tcp_plb.c || {
    echo "::error::net/ipv4/tcp_plb.c is missing after patching."
    exit 1
  }
  echo "[+] Applied BBRv3 + TCP PLB backport."
}

# Six small, independent, well-attributed community tunables (vendored from
# WildKernels/kernel_patches -- see wildkernels-tunables.patch.source for
# where each one comes from and what was checked before adopting it). None
# touch an ABI-frozen struct, so applied unconditionally like the rkbkosp
# backports above.
apply_wildkernels_tunables() {
  local patch_dir="$1"
  local patch_file

  for patch_file in \
    wildkernels-reduce-cache-pressure.patch \
    wildkernels-f2fs-reduce-congestion.patch \
    wildkernels-avoid-s2idle-wake-attempts.patch \
    wildkernels-reduce-pci-pme-wakeups.patch \
    wildkernels-minimise-alarmtimer-wakeup.patch \
    wildkernels-silence-system-logspam.patch \
  ; do
    test -f "${patch_dir}/${patch_file}" || {
      echo "::error::Tunable patch ${patch_file} is missing from ${patch_dir}."
      exit 1
    }
    patch -p1 --forward --no-backup-if-mismatch < "${patch_dir}/${patch_file}" || {
      echo "::error::Tunable patch ${patch_file} did not apply to this kernel source."
      exit 1
    }
  done

  grep -Fq 'int sysctl_vfs_cache_pressure __read_mostly = 50;' fs/dcache.c || {
    echo "::error::reduce-cache-pressure tunable is not present in fs/dcache.c after patching."
    exit 1
  }
  grep -Fq '#define	DEFAULT_IO_TIMEOUT	(msecs_to_jiffies(6))' fs/f2fs/f2fs.h || {
    echo "::error::f2fs-reduce-congestion tunable is not present in fs/f2fs/f2fs.h after patching."
    exit 1
  }
  grep -Fq 'atomic_inc_return_relaxed(&pm_abort_suspend) == 1' drivers/base/power/wakeup.c || {
    echo "::error::avoid-s2idle-wake-attempts tunable is not present in drivers/base/power/wakeup.c after patching."
    exit 1
  }
  grep -Fq '#define PME_TIMEOUT 4000' drivers/pci/pci.c || {
    echo "::error::reduce-pci-pme-wakeups tunable is not present in drivers/pci/pci.c after patching."
    exit 1
  }
  grep -Fq 'pm_wakeup_event(dev, ktime_to_ms(min) + 1);' kernel/time/alarmtimer.c || {
    echo "::error::minimise-alarmtimer-wakeup tunable is not present in kernel/time/alarmtimer.c after patching."
    exit 1
  }
  grep -Fq 'strstr(line, "healthd")' kernel/printk/printk.c || {
    echo "::error::silence-system-logspam tunable is not present in kernel/printk/printk.c after patching."
    exit 1
  }
  echo "[+] Applied WildKernels tunables (cache pressure, F2FS congestion, s2idle wake, PCI PME, alarmtimer wakeup, logspam)."
}

# Second WildKernels batch: raw CPU/scheduler/storage efficiency rather than
# the battery-tunables batch above (see wildkernels-perf-batch.patch.source
# for per-patch detail and the memcmp rebuild's provenance). Applied
# unconditionally like the first batch -- none are feature-gated, all are
# either upstream fixes or independent, reversible-at-runtime tunables.
apply_wildkernels_perf_batch() {
  local patch_dir="$1"
  local patch_file

  for patch_file in \
    wildkernels-int-sqrt.patch \
    wildkernels-memcpy-prefetch.patch \
    wildkernels-cpu-scan-order.patch \
    wildkernels-f2fs-fsync-blocks.patch \
    wildkernels-silence-irq-logspam.patch \
    wildkernels-disable-cache-hot-buddy.patch \
    wildkernels-f2fs-gc-sleep-time.patch \
    wildkernels-memcmp-optimized.patch \
    wildkernels-kernfs-stackbuf.patch \
    wildkernels-rcu-unbound.patch \
  ; do
    test -f "${patch_dir}/${patch_file}" || {
      echo "::error::Perf-batch patch ${patch_file} is missing from ${patch_dir}."
      exit 1
    }
    patch -p1 --forward --no-backup-if-mismatch < "${patch_dir}/${patch_file}" || {
      echo "::error::Perf-batch patch ${patch_file} did not apply to this kernel source."
      exit 1
    }
  done

  grep -Fq 'register unsigned long tmp;' lib/math/int_sqrt.c || {
    echo "::error::int-sqrt rewrite is not present in lib/math/int_sqrt.c after patching."
    exit 1
  }
  grep -Fq 'prfm    pldl1strm, [src, #(1*L1_CACHE_BYTES)]' arch/arm64/lib/copy_template.S || {
    echo "::error::memcpy-prefetch hint is not present in arch/arm64/lib/copy_template.S after patching."
    exit 1
  }
  grep -Fq 'for_each_cpu_wrap(cpu, cpus, target + 1) {' kernel/sched/fair.c || {
    echo "::error::cpu-scan-order fix is not present in kernel/sched/fair.c after patching."
    exit 1
  }
  grep -Fq '#define DEF_MIN_FSYNC_BLOCKS	20' fs/f2fs/segment.h || {
    echo "::error::f2fs-fsync-blocks tunable is not present in fs/f2fs/segment.h after patching."
    exit 1
  }
  grep -Fq 'pr_debug_ratelimited("IRQ%u: set affinity failed' kernel/irq/cpuhotplug.c || {
    echo "::error::silence-irq-logspam fix is not present in kernel/irq/cpuhotplug.c after patching."
    exit 1
  }
  grep -Fq 'SCHED_FEAT(CACHE_HOT_BUDDY, false)' kernel/sched/features.h || {
    echo "::error::disable-cache-hot-buddy tunable is not present in kernel/sched/features.h after patching."
    exit 1
  }
  grep -Fq 'DEF_GC_THREAD_URGENT_SLEEP_TIME	50' fs/f2fs/gc.h || {
    echo "::error::f2fs-gc-sleep-time tunable is not present in fs/f2fs/gc.h after patching."
    exit 1
  }
  grep -Fq 'SYM_FUNC_START_WEAK_PI(memcmp)' arch/arm64/lib/memcmp.S || {
    echo "::error::memcmp-optimized rewrite is not present in arch/arm64/lib/memcmp.S after patching."
    exit 1
  }
  grep -Fq 'umaxp	v0.16b, v0.16b, v0.16b' arch/arm64/lib/memcmp.S || {
    echo "::error::memcmp-optimized NEON loop is not present in arch/arm64/lib/memcmp.S after patching."
    exit 1
  }
  grep -Fq 'char buf_onstack[SZ_64] __aligned(sizeof(long));' fs/kernfs/file.c || {
    echo "::error::kernfs on-stack write buffer is not present in fs/kernfs/file.c after patching."
    exit 1
  }
  grep -Fq 'WQ_MEM_RECLAIM | WQ_UNBOUND' kernel/rcu/tree.c || {
    echo "::error::rcu_gp/rcu_par_gp WQ_UNBOUND flag is not present in kernel/rcu/tree.c after patching."
    exit 1
  }
  echo "[+] Applied WildKernels perf batch (int_sqrt, memcpy prefetch, CPU scan order, F2FS fsync/GC, IRQ logspam, cache-hot-buddy, memcmp, kernfs stack buffer, unbound RCU GP workqueues)."
}

# Third WildKernels batch: power/suspend behavior, not raw throughput. Both
# patches are deliberate trade-offs rather than free wins -- see
# wildkernels-power-batch.patch.source for the reasoning behind each.
# Applied unconditionally once confirmed, same as the two batches above.
apply_wildkernels_power_batch() {
  local patch_dir="$1"
  local patch_file

  for patch_file in \
    wildkernels-reduce-freeze-timeout.patch \
    wildkernels-timeout-wakelocks.patch \
  ; do
    test -f "${patch_dir}/${patch_file}" || {
      echo "::error::Power-batch patch ${patch_file} is missing from ${patch_dir}."
      exit 1
    }
    patch -p1 --forward --no-backup-if-mismatch < "${patch_dir}/${patch_file}" || {
      echo "::error::Power-batch patch ${patch_file} did not apply to this kernel source."
      exit 1
    }
  done

  grep -Fq 'unsigned int __read_mostly freeze_timeout_msecs = MSEC_PER_SEC;' kernel/power/process.c || {
    echo "::error::reduce-freeze-timeout change is not present in kernel/power/process.c after patching."
    exit 1
  }
  grep -Fq "Don't let anything in Android change the freeze timeout" kernel/power/main.c || {
    echo "::error::reduce-freeze-timeout sysfs guard is not present in kernel/power/main.c after patching."
    exit 1
  }
  grep -Fq '__pm_wakeup_event(wl->ws, 500);' kernel/power/wakelock.c || {
    echo "::error::timeout-wakelocks change is not present in kernel/power/wakelock.c after patching."
    exit 1
  }
  echo "[+] Applied WildKernels power batch (1s freeze timeout, 500ms cap on legacy indefinite wakelocks)."
}

# EXPERIMENTAL, self-authored (not vendored from WildKernels or any other
# external source). Gives the WALT cpufreq governor a small, asymmetric
# up/down rate-limit debounce instead of the stock 0us/0us, which was
# confirmed live via sysfs on a flashed OnePlus 11 (every cluster policy
# shipped with up_rate_limit_us=0 and down_rate_limit_us=0 -- no rate
# limiting at all). See experimental-walt-rate-limit.patch.source for the
# full reasoning and the values chosen. Applied unconditionally, same as
# the WildKernels batches, but flagged as experimental/unverified-by-others
# in the README since it has not been field-tested by anyone but us yet.
apply_experimental_walt_rate_limit() {
  local patch_dir="$1"
  local patch_file="experimental-walt-rate-limit.patch"

  test -f "${patch_dir}/${patch_file}" || {
    echo "::error::${patch_file} is missing from ${patch_dir}."
    exit 1
  }
  patch -p1 --forward --no-backup-if-mismatch < "${patch_dir}/${patch_file}" || {
    echo "::error::${patch_file} did not apply to this kernel source."
    exit 1
  }

  grep -Fq 'tunables->up_rate_limit_us = 4000;' kernel/sched/walt/cpufreq_walt.c || {
    echo "::error::WALT up_rate_limit_us default is not present in cpufreq_walt.c after patching."
    exit 1
  }
  grep -Fq 'tunables->down_rate_limit_us = 2000;' kernel/sched/walt/cpufreq_walt.c || {
    echo "::error::WALT down_rate_limit_us default is not present in cpufreq_walt.c after patching."
    exit 1
  }
  echo "[+] Applied experimental WALT rate-limit tuning (up=4000us, down=2000us, was 0/0)."
}

# Experimental alternative to the WALT tuning above: instead of hand-tuning
# the vendor WALT governor, redirect the sysfs governor-store path to force
# schedutil (WildKernels' cpufreq_force_schedutil_5.15.patch, which targets
# exactly this class of device: OPLUS vendor init selects "uag"/"walt" as
# the boot-time governor, and this patch rewrites that request to
# "schedutil"), then load Sultan Alsawaf's schedutil tuning series on top.
# This replaces WALT's cpufreq decision-making entirely (vendor
# hispeed_load/hispeed_freq tunables become inert); it is NOT combined with
# apply_experimental_walt_rate_limit() above -- the caller picks one or the
# other via CPU_GOVERNOR_SCHEDUTIL. Community-authored (WildKernels/Sultan
# Alsawaf), but not confirmed field-tested specifically on SM8550/kalama, so
# flagged experimental same as the WALT tuning it replaces.
apply_cpufreq_force_schedutil() {
  local patch_dir="$1"
  local patch_file

  for patch_file in \
    wildkernels-cpufreq-force-schedutil.patch \
    wildkernels-schedutil-sultan.patch \
  ; do
    test -f "${patch_dir}/${patch_file}" || {
      echo "::error::${patch_file} is missing from ${patch_dir}."
      exit 1
    }
    patch -p1 --forward --no-backup-if-mismatch < "${patch_dir}/${patch_file}" || {
      echo "::error::${patch_file} did not apply to this kernel source."
      exit 1
    }
  done

  grep -Fq 'strcpy(str_governor, "schedutil");' drivers/cpufreq/cpufreq.c || {
    echo "::error::cpufreq governor force-redirect is not present in cpufreq.c after patching."
    exit 1
  }
  grep -Fq 'tunables->rate_limit_us = 2000;' kernel/sched/cpufreq_schedutil.c || {
    echo "::error::schedutil default rate_limit_us is not present in cpufreq_schedutil.c after patching."
    exit 1
  }
  grep -Fq 'static bool sugov_should_rate_limit(struct sugov_policy *sg_policy, u64 time)' kernel/sched/cpufreq_schedutil.c || {
    echo "::error::sugov_should_rate_limit() is not present in cpufreq_schedutil.c after patching."
    exit 1
  }
  echo "[+] Applied cpufreq governor force-redirect + Sultan-tuned schedutil (replacing WALT as the active cpufreq governor)."
}

# Vendors WildKernels' adios_ioscheduler_5.15.patch (upstream: Masahito
# Suzuki's ADIOS v4, "4.0.0-rc1") as a new, selectable MQ I/O scheduler
# (block/adios.c). It predicts each request's device time from past
# completions, bounds what is in flight by it, and uses that same cost to
# prioritize reads over writes, share the device fairly between
# processes/cgroups, and honor I/O priorities -- aimed at low worst-case
# read latency (UI/app responsiveness) without giving up throughput. See
# apply_adios_ioscheduler_config() for why it stays opt-in, non-default.
apply_adios_ioscheduler() {
  local patch_dir="$1"
  local patch_file="wildkernels-adios-ioscheduler.patch"

  test -f "${patch_dir}/${patch_file}" || {
    echo "::error::${patch_file} is missing from ${patch_dir}."
    exit 1
  }
  patch -p1 --forward --no-backup-if-mismatch < "${patch_dir}/${patch_file}" || {
    echo "::error::${patch_file} did not apply to this kernel source."
    exit 1
  }

  test -f block/adios.c || {
    echo "::error::block/adios.c is missing after applying ${patch_file}."
    exit 1
  }
  grep -Fq 'config MQ_IOSCHED_ADIOS' block/Kconfig.iosched || {
    echo "::error::MQ_IOSCHED_ADIOS Kconfig entry is not present in block/Kconfig.iosched after patching."
    exit 1
  }
  echo "[+] Applied ADIOS I/O scheduler (block/adios.c, selectable via CONFIG_MQ_IOSCHED_ADIOS, not made the system default)."
}
