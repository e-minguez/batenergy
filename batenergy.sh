#!/usr/bin/env bash
# systemd-sleep hook: report battery drain across suspend/hibernate.
# Called by systemd-sleep as: batenergy.sh pre|post <sleep-type>
# post spawns: batenergy.sh report <sleep-type> <start> <energy-start> <resume-time>

# Overrides exist only for testing; systemd-sleep runs with a clean env.
FILE=${BATENERGY_FILE:-/run/batenergy.dat}
PS_DIR=${BATENERGY_PS_DIR:-/sys/class/power_supply}
NOTIFY_DIR=${BATENERGY_NOTIFY_DIR:-}
ADP=("$PS_DIR"/A*)
BAT=("$PS_DIR"/BAT*)

USER="edu"
USERID=$(id -u "${USER}")
NOTIFY_DIR=${NOTIFY_DIR:-/run/user/${USERID}}

MIN_RATE_SECONDS=600 # below this, drain rate per hour is meaningless
SAMPLES=5            # readings per measurement
SAMPLE_GAP=0.3       # seconds between readings (driver caches ~1s)
SETTLE_TIMEOUT=10    # seconds to wait for fresh readings after resume

[[ -e ${BAT[0]} ]] || exit 0
BAT_PATH=${BAT[0]}

state=$1
sleep_type=$2

# Read a sysfs attribute; prints nothing if missing or unreadable.
sysread() {
	local v
	v=$(cat "$BAT_PATH/$1" 2>/dev/null) || return 1
	[[ $v =~ ^[0-9]+$ ]] || return 1
	printf '%s' "$v"
}

# Reference voltage (µV) to convert charge (µAh) to energy. Fixed so
# readings stay comparable regardless of the voltage under load.
voltage_ref() {
	sysread voltage_min_design || sysread voltage_now
}

# Full capacity in mWh.
read_full() {
	local v
	if v=$(sysread energy_full); then
		echo $((v / 1000))
	elif v=$(sysread charge_full) && vr=$(voltage_ref); then
		echo $((v * vr / 1000000000))
	fi
}

# One raw reading of current energy in mWh. Fails on missing/zero values.
read_now_once() {
	local v vr
	if v=$(sysread energy_now); then
		v=$((v / 1000))
	elif v=$(sysread charge_now) && vr=$(voltage_ref); then
		v=$((v * vr / 1000000000))
	else
		return 1
	fi
	((v > 0)) || return 1
	echo "$v"
}

# Median of several valid readings; falls back to capacity% * full.
read_now() {
	local vals=() v i
	for ((i = 0; i < SAMPLES; i++)); do
		v=$(read_now_once) && vals+=("$v")
		((i < SAMPLES - 1)) && sleep "$SAMPLE_GAP"
	done
	if ((${#vals[@]})); then
		printf '%s\n' "${vals[@]}" | sort -n | sed -n "$(((${#vals[@]} + 1) / 2))p"
		return 0
	fi
	local pct
	if pct=$(sysread capacity) && ((pct > 0 && energy_full > 0)); then
		echo "capacity fallback used (${pct}%)" >&2
		echo $((pct * energy_full / 100))
		return 0
	fi
	return 1
}

# After resume the EC/SBS driver can serve stale values. Poll until two
# consecutive medians agree within 1% of full capacity or timeout hits.
read_now_settled() {
	local prev cur deadline=$((SECONDS + SETTLE_TIMEOUT)) tol=$((energy_full / 100))
	prev=$(read_now) || prev=""
	while ((SECONDS < deadline)); do
		sleep 1
		cur=$(read_now) || continue
		if [[ -n $prev ]]; then
			local d=$((cur - prev))
			((d < 0)) && d=$((-d))
			if ((d <= tol)); then
				echo "$cur"
				return 0
			fi
		fi
		prev=$cur
	done
	[[ -n $prev ]] && echo "$prev" && return 0
	return 1
}

# Returns 0 if on mains (charging, full, or adapter online).
on_mains() {
	local status online
	status=$(cat "$BAT_PATH/status" 2>/dev/null)
	[[ $status == Charging ]] && return 0
	if [[ -f ${ADP[0]}/online ]]; then
		read -r online <"${ADP[0]}/online"
		((online)) && return 0
	fi
	return 1
}

log_raw() {
	local a out=""
	for a in status capacity energy_now energy_full charge_now charge_full voltage_now current_now; do
		[[ -e $BAT_PATH/$a ]] && out+="$a=$(cat "$BAT_PATH/$a" 2>/dev/null) "
	done
	echo "raw($1): ${out% }"
}

notify() {
	printf '%s' "$1" >"$NOTIFY_DIR/batenergy.notify"
	((EUID == 0)) && chown "${USER}:" "$NOTIFY_DIR/batenergy.notify"
}

# pct <value> <full> <decimals>
pct() { awk -v v="$1" -v f="$2" -v d="$3" 'BEGIN { printf "%.*f", d, v * 100 / f }'; }

energy_full=$(read_full)
energy_full=${energy_full:-0}

case $state in
pre)
	rm -f "$FILE" # never let stale data survive into the next cycle
	log_raw pre
	if on_mains; then
		echo "On mains; not recording baseline."
		exit 0
	fi
	if ! energy_now=$(read_now); then
		echo "No valid battery reading; not recording baseline."
		exit 0
	fi
	now=$(date +%s)
	echo "Saving time ($now) and battery energy ($energy_now mWh) before sleeping ($sleep_type)."
	printf '%s\n%s\n' "$now" "$energy_now" >"$FILE"
	;;
post)
	if [[ ! -f $FILE ]]; then
		echo "No baseline recorded before sleep; nothing to report."
		exit 0
	fi
	{ read -r prev; read -r energy_prev; } <"$FILE"
	rm -f "$FILE"
	now=$(date +%s)
	if ! [[ $prev =~ ^[0-9]+$ && $energy_prev =~ ^[0-9]+$ ]] || ((energy_prev == 0)); then
		echo "Invalid baseline ($prev/$energy_prev); nothing to report."
		exit 0
	fi
	# systemd-sleep keeps user.slice frozen until post hooks return, and
	# kills leftover children of this hook. Hand the slow settle-and-report
	# step to a transient unit so the desktop thaws immediately.
	if [[ -z ${BATENERGY_INLINE:-} ]] && command -v systemd-run >/dev/null &&
		timeout 3 systemd-run --no-block --no-ask-password --collect --quiet --unit="batenergy-report-$now" \
			"$(readlink -f "$0")" report "$sleep_type" "$prev" "$energy_prev" "$now"; then
		echo "Report handed to batenergy-report-$now.service."
		exit 0
	fi
	;&
report)
	if [[ $state == report ]]; then
		prev=$3 energy_prev=$4 now=$5
		if ! [[ $prev =~ ^[0-9]+$ && $energy_prev =~ ^[0-9]+$ && $now =~ ^[0-9]+$ ]]; then
			echo "Usage: $0 report <sleep-type> <start> <energy-start> <resume-time>" >&2
			exit 1
		fi
	fi
	if on_mains; then
		log_raw post
		echo "On mains after resume; skipping stats."
		exit 0
	fi
	if ! energy_now=$(read_now_settled); then
		log_raw post
		echo "No valid battery reading after resume; skipping stats."
		exit 0
	fi
	log_raw post

	time_diff=$((now - prev))
	((time_diff <= 0)) && time_diff=1
	days=$((time_diff / 86400))
	hours=$((time_diff % 86400 / 3600))
	minutes=$((time_diff % 3600 / 60))
	seconds=$((time_diff % 60))
	duration="${hours}h ${minutes}m"
	((days)) && duration="${days}d $duration"
	((time_diff < 60)) && duration="${seconds}s"

	energy_diff=$((energy_now - energy_prev)) # mWh, negative = drain
	MESSAGE="Slept ${duration} (${sleep_type}).
Energy: ${energy_prev} → ${energy_now} mWh (${energy_diff} mWh"
	if ((energy_full > 0)); then
		MESSAGE+=", $(pct "$energy_diff" "$energy_full" 1) %"
	fi
	MESSAGE+=")."
	if ((time_diff >= MIN_RATE_SECONDS)); then
		avg_rate=$((energy_diff * 3600 / time_diff)) # mW
		MESSAGE+="
Average rate: ${avg_rate} mW"
		((energy_full > 0)) && MESSAGE+=" ($(pct "$avg_rate" "$energy_full" 2) %/h)"
		MESSAGE+="."
	else
		MESSAGE+="
Too short for a reliable rate."
	fi
	if ((energy_diff > 0)); then
		MESSAGE+="
Warning: charge rose on battery; gauge reading likely unreliable."
	fi
	echo "$MESSAGE"
	notify "$MESSAGE"
	;;
esac
exit 0
