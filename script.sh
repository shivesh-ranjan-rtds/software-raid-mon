#!/usr/bin/env bash
#
# mdadm_monitor.sh — Single-call mdadm metrics exporter for Zabbix LLD
# Place at: /usr/local/bin/mdadm_monitor.sh
# UserParameter: user.mdadm.data,sudo /usr/local/bin/mdadm_monitor.sh
#
# Outputs a single JSON object:
# {
#   "arrays": [ ... ],      <-- per-array metrics + nested member disks
#   "array_count": N,
#   "degraded_count": N,
#   "timestamp": epoch
# }
#
# Requires: mdadm, jq (optional but recommended), sudo for mdadm --detail
#

set -euo pipefail

# --- helpers ---
to_json_string() { printf '%s' "$1" | python3 -c 'import sys,json; print(json.dumps(sys.stdin.read().strip()))'; }

# --- collect arrays ---
mapfile -t MD_DEVICES < <(find /dev -maxdepth 1 -name 'md*' ! -name 'md' -type b 2>/dev/null | sort)

if [[ ${#MD_DEVICES[@]} -eq 0 ]]; then
    # No arrays — still valid JSON so Zabbix doesn't error
    printf '{"arrays":[],"array_count":0,"degraded_count":0,"timestamp":%d}\n' "$(date +%s)"
    exit 0
fi

ARRAYS_JSON="["
DEGRADED_TOTAL=0
FIRST_ARRAY=1

for md in "${MD_DEVICES[@]}"; do
    DETAIL=$(sudo mdadm --detail "$md" 2>/dev/null) || continue
    MDSTAT_NAME=$(basename "$md")

    # --- parse key fields from --detail ---
    raid_level=$(echo "$DETAIL"       | awk '/Raid Level/{print $NF}')
    array_size=$(echo "$DETAIL"       | awk '/Array Size/{print $4}')          # in KiB
    state=$(echo "$DETAIL"            | awk '/^ *State :/{$1=$2=""; gsub(/^[ ]+/,"",$0); print}')
    active_devices=$(echo "$DETAIL"   | awk '/Active Devices/{print $NF}')
    working_devices=$(echo "$DETAIL"  | awk '/Working Devices/{print $NF}')
    failed_devices=$(echo "$DETAIL"   | awk '/Failed Devices/{print $NF}')
    spare_devices=$(echo "$DETAIL"    | awk '/Spare Devices/{print $NF}')
    total_devices=$(echo "$DETAIL"    | awk '/Total Devices/{print $NF}')
    raid_devices=$(echo "$DETAIL"     | awk '/Raid Devices/{print $NF}')
    uuid=$(echo "$DETAIL"             | awk '/UUID/{print $NF}')

    # --- rebuild / resync progress from /proc/mdstat ---
    MDSTAT_BLOCK=$(awk "/^${MDSTAT_NAME} :/,/^$/" /proc/mdstat 2>/dev/null)
    sync_action="idle"
    sync_pct="100"
    sync_speed="0"
    sync_eta="0"

    if echo "$MDSTAT_BLOCK" | grep -qE '(recovery|resync|reshape|check)'; then
        sync_action=$(echo "$MDSTAT_BLOCK" | grep -oE '(recovery|resync|reshape|check)' | head -1)
        sync_pct=$(echo "$MDSTAT_BLOCK"    | grep -oP '[\d.]+(?=%)' | head -1)
        sync_speed=$(echo "$MDSTAT_BLOCK"  | grep -oP '[\d.]+(?=K/sec)' | head -1)
        sync_eta_raw=$(echo "$MDSTAT_BLOCK"| grep -oP 'finish=\K[\d.]+' | head -1)
        sync_eta="${sync_eta_raw:-0}"
    fi

    # --- bitmap ---
    bitmap="none"
    if echo "$DETAIL" | grep -q "Intent Bitmap"; then
        bitmap="present"
    fi

    # --- degraded flag ---
    is_degraded=0
    if echo "$state" | grep -qi 'degraded'; then
        is_degraded=1
        DEGRADED_TOTAL=$((DEGRADED_TOTAL + 1))
    fi

    # --- member disks ---
    MEMBERS_JSON="["
    FIRST_MEMBER=1
    while IFS= read -r line; do
        # Lines like:  "  0   8   1   0   active sync   /dev/sda1"
        dev=$(echo "$line"  | awk '{print $NF}')
        mdisk_state=$(echo "$line" | awk '{
            s=""
            for(i=4;i<NF;i++){
                if(s!="") s=s" ";
                s=s$i
            }
            print s
        }')
        slot=$(echo "$line" | awk '{print $1}')

        # Determine simple status: ok / faulty / spare / rebuilding
        simple_state="ok"
        if echo "$mdisk_state" | grep -qi 'faulty'; then
            simple_state="faulty"
        elif echo "$mdisk_state" | grep -qi 'spare'; then
            if echo "$mdisk_state" | grep -qi 'rebuilding'; then
                simple_state="rebuilding"
            else
                simple_state="spare"
            fi
        fi

        [[ $FIRST_MEMBER -eq 1 ]] && FIRST_MEMBER=0 || MEMBERS_JSON+=","
        MEMBERS_JSON+=$(printf '{"dev":"%s","slot":"%s","state":"%s","simple_state":"%s"}' \
            "$dev" "$slot" "$mdisk_state" "$simple_state")
    done < <(echo "$DETAIL" | awk '/Number   Major   Minor   RaidDevice State/,0' | tail -n +2 | grep -E '^\s+[0-9]')

    # Capture removed/failed lines (shown differently)
    while IFS= read -r line; do
        dev=$(echo "$line"  | awk '{print $NF}')
        slot=$(echo "$line" | awk '{print $1}')
        [[ $FIRST_MEMBER -eq 1 ]] && FIRST_MEMBER=0 || MEMBERS_JSON+=","
        MEMBERS_JSON+=$(printf '{"dev":"%s","slot":"%s","state":"faulty removed","simple_state":"faulty"}' \
            "$dev" "$slot")
    done < <(echo "$DETAIL" | awk '/Number   Major   Minor   RaidDevice State/,0' | tail -n +2 | grep -iE 'removed|faulty' || true)

    MEMBERS_JSON+="]"

    # --- build array JSON ---
    [[ $FIRST_ARRAY -eq 1 ]] && FIRST_ARRAY=0 || ARRAYS_JSON+=","
    ARRAYS_JSON+=$(cat <<JSONEOF
{
  "md_device":"${md}",
  "md_name":"${MDSTAT_NAME}",
  "raid_level":"${raid_level}",
  "uuid":"${uuid}",
  "array_size_kb":${array_size:-0},
  "state":"${state}",
  "is_degraded":${is_degraded},
  "raid_devices":${raid_devices:-0},
  "total_devices":${total_devices:-0},
  "active_devices":${active_devices:-0},
  "working_devices":${working_devices:-0},
  "failed_devices":${failed_devices:-0},
  "spare_devices":${spare_devices:-0},
  "sync_action":"${sync_action}",
  "sync_percent":${sync_pct:-100},
  "sync_speed_kb":${sync_speed:-0},
  "sync_eta_min":${sync_eta:-0},
  "bitmap":"${bitmap}",
  "members":${MEMBERS_JSON}
}
JSONEOF
)

done

ARRAYS_JSON+="]"

# --- final output ---
printf '{"arrays":%s,"array_count":%d,"degraded_count":%d,"timestamp":%d}\n' \
    "$ARRAYS_JSON" "${#MD_DEVICES[@]}" "$DEGRADED_TOTAL" "$(date +%s)"
