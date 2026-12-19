#!/usr/bin/env bash
# Shared AMD eligibility checks. Sourced by the stream and one-shot helper.
# All operations are Bash builtins; no GPU telemetry is read here.
# Globals form the interface consumed by both callers.
# shellcheck disable=SC2034

gpu_policy_clock() {
  local uptime rest path=${QUADRANT_UPTIME_PATH:-/proc/uptime}
  GPU_POLICY_NOW=0
  if [[ -r $path ]] && read -r uptime rest < "$path" && [[ $uptime =~ ^(0|[1-9][0-9]*)\.([0-9]{2})$ ]]; then
    GPU_POLICY_NOW=$(( 10#${BASH_REMATCH[1]} * 1000 + 10#${BASH_REMATCH[2]} * 10 ))
  fi
}

# v1, generation, CLOCK_BOOTTIME expiry milliseconds, demand/path/vendor for
# dedicated (0=held, 1=live, 2=AMD background) and integrated (0|1) roles, plus
# optional background deadline and last-attempt timestamps (ms).
gpu_policy_control() {
  local file=$1 line="" extra_line="" rest="" version=""
  local -a cols=()
  GPU_POLICY_GEN=0 GPU_POLICY_EXPIRY=0
  GPU_POLICY_DEMAND=0 GPU_POLICY_PATH=- GPU_POLICY_VENDOR=-
  GPU_POLICY_IGPU_DEMAND=0 GPU_POLICY_IGPU_PATH=- GPU_POLICY_IGPU_VENDOR=-
  GPU_POLICY_BG_NOT_BEFORE=0 GPU_POLICY_BG_LAST_ATTEMPT=0
  [[ -f $file && -r $file && ! -L $file ]] || return 1
  {
    IFS= read -r line || return 1
    if IFS= read -r extra_line || [[ -n $extra_line ]]; then
      return 1
    fi
  } < "$file"
  [[ -n $line && $line != *$'\r'* ]] || return 1
  rest=$line
  while [[ $rest == *$'\t'* ]]; do
    cols+=("${rest%%$'\t'*}")
    rest=${rest#*$'\t'}
  done
  cols+=("$rest")
  (( ${#cols[@]} == 9 || ${#cols[@]} == 10 || ${#cols[@]} == 11 )) || return 1
  version=${cols[0]}
  GPU_POLICY_GEN=${cols[1]}
  GPU_POLICY_EXPIRY=${cols[2]}
  GPU_POLICY_DEMAND=${cols[3]}
  GPU_POLICY_PATH=${cols[4]}
  GPU_POLICY_VENDOR=${cols[5]}
  GPU_POLICY_IGPU_DEMAND=${cols[6]}
  GPU_POLICY_IGPU_PATH=${cols[7]}
  GPU_POLICY_IGPU_VENDOR=${cols[8]}
  [[ $version == 1 && $GPU_POLICY_GEN =~ ^[1-9][0-9]{0,12}$ \
    && $GPU_POLICY_EXPIRY =~ ^[1-9][0-9]{0,14}$ \
    && $GPU_POLICY_DEMAND =~ ^[012]$ && $GPU_POLICY_IGPU_DEMAND =~ ^[01]$ \
    && $GPU_POLICY_VENDOR =~ ^(-|amd|intel)$ && $GPU_POLICY_IGPU_VENDOR =~ ^(-|amd|intel)$ ]] || return 1
  [[ $GPU_POLICY_DEMAND != 2 || $GPU_POLICY_VENDOR == amd ]] || return 1
  if (( ${#cols[@]} >= 10 )); then
    [[ ${cols[9]} =~ ^(0|[1-9][0-9]{0,14})$ ]] || return 1
    GPU_POLICY_BG_NOT_BEFORE=${cols[9]}
  fi
  if (( ${#cols[@]} == 11 )); then
    [[ ${cols[10]} =~ ^(0|[1-9][0-9]{0,14})$ ]] || return 1
    GPU_POLICY_BG_LAST_ATTEMPT=${cols[10]}
  fi
  local target root=${QUADRANT_SYS_PATH:-/sys}
  root=${root%/}
  for target in "$GPU_POLICY_PATH" "$GPU_POLICY_IGPU_PATH"; do
    [[ $target == - ]] && continue
    [[ $target == "$root"/class/drm/* && $target =~ /class/drm/card[0-9]+/device$ \
      && $target != *..* && $target != *[$'\t\r\n ']* ]] || return 1
  done
  gpu_policy_clock
  (( GPU_POLICY_NOW > 0 && GPU_POLICY_EXPIRY >= GPU_POLICY_NOW \
    && GPU_POLICY_EXPIRY <= GPU_POLICY_NOW + 10000 ))
}

gpu_policy_requested() {
  local file=$1 generation=$2 target=$3
  gpu_policy_control "$file" || return 1
  [[ $generation == "$GPU_POLICY_GEN" ]] || return 1
  [[ $GPU_POLICY_DEMAND == 1 && $GPU_POLICY_PATH == "$target" ]] \
    || [[ $GPU_POLICY_IGPU_DEMAND == 1 && $GPU_POLICY_IGPU_PATH == "$target" ]]
}

# Missing optional PM attributes are distinct from unreadable/invalid ones.
# A successful status read is only a check, not a lock against a transition.
# Background collection requires positively confirmed active status plus a
# validated control mode and bounded autosuspend delay (<= 58000 ms).
gpu_policy_pm() {
  local dev=$1 value="" path=$1/power/runtime_status
  local control_mode=missing delay_mode=missing sign="" digits="" mag=0
  GPU_POLICY_STATE=unavailable GPU_POLICY_PM=unavailable
  GPU_POLICY_DELAY_MS=0 GPU_POLICY_BG_ELIGIBLE=0 GPU_POLICY_BG_INTERVAL_MS=10000
  [[ -d $dev ]] || return 1
  if [[ ! -e $path ]]; then return 0; fi
  if ! { IFS= read -r value < "$path"; } 2>/dev/null; then
    GPU_POLICY_STATE=failed GPU_POLICY_PM=unreadable
    return 1
  fi
  GPU_POLICY_PM=$value
  case $value in
    suspended) GPU_POLICY_STATE=sleeping; return 1 ;;
    suspending|resuming) GPU_POLICY_STATE=transitioning; return 1 ;;
    unsupported) GPU_POLICY_STATE=unavailable; return 0 ;;
    active) GPU_POLICY_STATE=fresh ;;
    *) GPU_POLICY_STATE=failed; return 1 ;;
  esac
  path=$dev/power/control
  if [[ -e $path ]]; then
    if ! { IFS= read -r value < "$path"; } 2>/dev/null; then
      GPU_POLICY_STATE=failed GPU_POLICY_PM=unreadable
      return 1
    fi
    case $value in
      on) control_mode=on; GPU_POLICY_PM=disabled ;;
      auto) control_mode=auto ;;
      *) GPU_POLICY_STATE=failed; GPU_POLICY_PM=invalid; return 1 ;;
    esac
  else
    GPU_POLICY_PM=unavailable
    return 0
  fi
  path=$dev/power/autosuspend_delay_ms
  if [[ -e $path ]]; then
    if ! { IFS= read -r value < "$path"; } 2>/dev/null; then
      GPU_POLICY_STATE=failed GPU_POLICY_PM=unreadable
      return 1
    fi
    if [[ ! $value =~ ^(-?)([0-9]{1,10})$ ]]; then
      GPU_POLICY_STATE=failed GPU_POLICY_PM=invalid
      return 1
    fi
    sign=${BASH_REMATCH[1]}
    digits=${BASH_REMATCH[2]}
    mag=$(( 10#$digits ))
    if [[ -n $sign ]]; then
      if (( mag > 2147483648 )); then
        GPU_POLICY_STATE=failed GPU_POLICY_PM=invalid
        return 1
      fi
    elif (( mag > 2147483647 )); then
      GPU_POLICY_STATE=failed GPU_POLICY_PM=invalid
      return 1
    fi
    if [[ -n $sign && $mag -gt 0 ]]; then
      delay_mode=negative
      GPU_POLICY_PM=disabled
    else
      delay_mode=nonneg
      GPU_POLICY_DELAY_MS=$mag
    fi
  fi
  case $control_mode in
    on)
      GPU_POLICY_DELAY_MS=0
      GPU_POLICY_BG_ELIGIBLE=1
      GPU_POLICY_BG_INTERVAL_MS=10000
      ;;
    auto)
      case $delay_mode in
        missing)
          GPU_POLICY_DELAY_MS=6000
          GPU_POLICY_BG_ELIGIBLE=1
          GPU_POLICY_BG_INTERVAL_MS=10000
          ;;
        negative)
          GPU_POLICY_DELAY_MS=0
          GPU_POLICY_BG_ELIGIBLE=1
          GPU_POLICY_BG_INTERVAL_MS=10000
          ;;
        nonneg)
          if (( GPU_POLICY_DELAY_MS <= 58000 )); then
            GPU_POLICY_BG_ELIGIBLE=1
            GPU_POLICY_BG_INTERVAL_MS=$(( GPU_POLICY_DELAY_MS + 2000 ))
            (( GPU_POLICY_BG_INTERVAL_MS < 10000 )) && GPU_POLICY_BG_INTERVAL_MS=10000
          fi
          ;;
      esac
      ;;
  esac
  return 0
}
