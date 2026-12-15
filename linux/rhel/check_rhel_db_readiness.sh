#!/usr/bin/env bash
# =============================================================================
# Script:      check_rhel_db_readiness.sh
# Descripció:  Auditoria de només lectura per validar la preparació d'un node
#              RHEL (8/9) per a càrregues de bases de dades 24x7:
#                - Perfil actiu de tuned-adm
#                - Paràmetres de memòria virtual (vm.swappiness, vm.dirty_*)
#                - Estat de Transparent Huge Pages (THP)
#                - Límits de descriptors de fitxer (ulimit -n)
#                - Planificador I/O dels dispositius de bloc
#                - Disponibilitat d'eines d'observabilitat (iostat / sysstat)
# Seguretat:   Només lectura. Degradació controlada si falten utilitats.
# =============================================================================

set -uo pipefail

print_section() {
    printf "\n=== %s ===\n" "$1"
}

print_result() {
    local status="$1"
    local label="$2"
    local detail="$3"
    printf "[%-4s] %-30s %s\n" "$status" "$label" "$detail"
}

printf "RHEL DB Readiness Audit | Host: %s | Date: %s\n" "$(hostname -f 2>/dev/null || hostname)" "$(date '+%Y-%m-%d %H:%M:%S %Z')"

# -----------------------------------------------------------------------------
# 1. Perfil tuned-adm
# -----------------------------------------------------------------------------
print_section "Tuned Profile"
if command -v tuned-adm >/dev/null 2>&1; then
    active_profile="$(tuned-adm active 2>/dev/null || true)"
    if [[ -n "$active_profile" ]]; then
        if grep -Eqi '(mssql|throughput-performance|latency-performance|oracle|sap)' <<<"$active_profile"; then
            print_result "PASS" "tuned-adm" "$active_profile"
        else
            print_result "WARN" "tuned-adm" "$active_profile (recomanat: mssql o throughput-performance)"
        fi
    else
        print_result "WARN" "tuned-adm" "El servei tuned no ha retornat cap perfil actiu (comprovar systemctl status tuned)."
    fi
else
    print_result "WARN" "tuned-adm" "No instal·lat (degradació controlada: ometre validació de perfil tuned)."
fi

# -----------------------------------------------------------------------------
# 2. Paràmetres sysctl de memòria virtual
# -----------------------------------------------------------------------------
print_section "Kernel VM Parameters"
read_sysctl_param() {
    local param="$1"
    local proc_path="/proc/sys/${param//./\/}"
    if [[ -r "$proc_path" ]]; then
        cat "$proc_path"
    elif command -v sysctl >/dev/null 2>&1; then
        sysctl -n "$param" 2>/dev/null || true
    else
        echo ""
    fi
}

swappiness="$(read_sysctl_param "vm.swappiness")"
if [[ -n "$swappiness" ]]; then
    if [[ "$swappiness" =~ ^[0-9]+$ ]] && (( swappiness <= 10 )); then
        print_result "PASS" "vm.swappiness" "$swappiness (òptim per a BD: <= 10)"
    else
        print_result "WARN" "vm.swappiness" "$swappiness (recomanat per a BD: 1 a 10)"
    fi
else
    print_result "WARN" "vm.swappiness" "No accessible"
fi

dirty_ratio="$(read_sysctl_param "vm.dirty_ratio")"
if [[ -n "$dirty_ratio" ]]; then
    print_result "INFO" "vm.dirty_ratio" "$dirty_ratio"
else
    print_result "WARN" "vm.dirty_ratio" "No accessible"
fi

dirty_bg_ratio="$(read_sysctl_param "vm.dirty_background_ratio")"
if [[ -n "$dirty_bg_ratio" ]]; then
    print_result "INFO" "vm.dirty_background_ratio" "$dirty_bg_ratio"
else
    print_result "WARN" "vm.dirty_background_ratio" "No accessible"
fi

# -----------------------------------------------------------------------------
# 3. Transparent Huge Pages (THP)
# -----------------------------------------------------------------------------
print_section "Transparent Huge Pages (THP)"
thp_enabled_file="/sys/kernel/mm/transparent_hugepage/enabled"
thp_defrag_file="/sys/kernel/mm/transparent_hugepage/defrag"

if [[ -r "$thp_enabled_file" ]]; then
    thp_enabled="$(cat "$thp_enabled_file")"
    if grep -q '\[always\]' <<<"$thp_enabled"; then
        print_result "INFO" "THP enabled" "$thp_enabled (validar requisit del motor: SQL Server recomana always/madvise; Oracle/PG recomanen never)"
    else
        print_result "INFO" "THP enabled" "$thp_enabled"
    fi
else
    print_result "WARN" "THP enabled" "Fitxer $thp_enabled_file no disponible"
fi

if [[ -r "$thp_defrag_file" ]]; then
    thp_defrag="$(cat "$thp_defrag_file")"
    if grep -q '\[always\]' <<<"$thp_defrag"; then
        print_result "WARN" "THP defrag" "$thp_defrag (recomanat evitar [always] per prevenir latències de compactació)"
    else
        print_result "PASS" "THP defrag" "$thp_defrag"
    fi
else
    print_result "WARN" "THP defrag" "Fitxer $thp_defrag_file no disponible"
fi

# -----------------------------------------------------------------------------
# 4. Límits de descriptors de fitxer (ulimit -n)
# -----------------------------------------------------------------------------
print_section "File Descriptor Limits"
soft_nofile="$(ulimit -Sn 2>/dev/null || echo "unknown")"
hard_nofile="$(ulimit -Hn 2>/dev/null || echo "unknown")"

if [[ "$soft_nofile" =~ ^[0-9]+$ ]]; then
    if (( soft_nofile >= 65536 )); then
        print_result "PASS" "ulimit -n (soft/hard)" "${soft_nofile} / ${hard_nofile}"
    else
        print_result "WARN" "ulimit -n (soft/hard)" "${soft_nofile} / ${hard_nofile} (recomanat >= 65536 per a serveis de BD)"
    fi
else
    print_result "INFO" "ulimit -n (soft/hard)" "${soft_nofile} / ${hard_nofile}"
fi

# -----------------------------------------------------------------------------
# 5. Planificador I/O dels dispositius de bloc
# -----------------------------------------------------------------------------
print_section "Block Device I/O Schedulers"
found_block_devs=0
for sched_file in /sys/block/*/queue/scheduler; do
    [[ -r "$sched_file" ]] || continue
    dev_name="$(basename "$(dirname "$(dirname "$sched_file")")")"
    case "$dev_name" in
        loop*|ram*|sr*|dm-*)
            continue
            ;;
    esac
    found_block_devs=1
    sched_val="$(cat "$sched_file" 2>/dev/null || echo "unknown")"
    if grep -Eq '\[(none|mq-deadline|kyber)\]' <<<"$sched_val"; then
        print_result "PASS" "/dev/${dev_name}" "$sched_val"
    else
        print_result "WARN" "/dev/${dev_name}" "$sched_val (recomanat: none per NVMe/SAN o mq-deadline)"
    fi
done

if (( found_block_devs == 0 )); then
    print_result "INFO" "Block devices" "No s'han trobat dispositius físics a /sys/block/*/queue/scheduler"
fi

# -----------------------------------------------------------------------------
# 6. Disponibilitat d'eines de diagnòstic I/O (sysstat / iostat)
# -----------------------------------------------------------------------------
print_section "Observability Tools"
if command -v iostat >/dev/null 2>&1; then
    print_result "PASS" "iostat (sysstat)" "$(command -v iostat)"
else
    print_result "WARN" "iostat (sysstat)" "No instal·lat (degradació controlada: instal·lar paquet sysstat per a diagnòstic I/O)"
fi

printf "\nAuditoria finalitzada.\n"
exit 0
