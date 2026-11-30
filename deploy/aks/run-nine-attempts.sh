#!/bin/sh
set -eu

HARNESS_NS="${HARNESS_NS:-logs-bench-harness}"
PARSEABLE_NS="${PARSEABLE_NS:-logs-bench-parseable}"
LOKI_NS="${LOKI_NS:-logs-bench-loki}"
VL_NS="${VL_NS:-logs-bench-victorialogs}"
STATE_NS="${STATE_NS:-logs-bench-monitoring}"
STATE_CONFIGMAP="${STATE_CONFIGMAP:-benchmark-nine-run-state}"

RUN_SECONDS="${RUN_SECONDS:-5400}"
START_RATE="${START_RATE:-150000}"
RAMP_STEP="${RAMP_STEP:-20000}"
RAMP_MAX="${RAMP_MAX:-310000}"
MAX_STAGE=$(((RAMP_MAX - START_RATE) / RAMP_STEP))
BASELINE_SECONDS="${BASELINE_SECONDS:-600}"
MIN_SETTLE_SECONDS="${MIN_SETTLE_SECONDS:-3600}"
STABLE_WINDOW_SECONDS="${STABLE_WINDOW_SECONDS:-900}"
MAX_SETTLE_SECONDS="${MAX_SETTLE_SECONDS:-7200}"
SETTLE_POLL_SECONDS="${SETTLE_POLL_SECONDS:-60}"
DISK_STABLE_ABS_BYTES="${DISK_STABLE_ABS_BYTES:-8388608}"
DISK_STABLE_PERCENT_MILLI="${DISK_STABLE_PERCENT_MILLI:-1}"
QUIET_WRITE_BYTES_PER_SECOND="${QUIET_WRITE_BYTES_PER_SECOND:-65536}"
RESUME_FROM_PROFILE="${RESUME_FROM_PROFILE:-}"
RESUME_FROM_ATTEMPT="${RESUME_FROM_ATTEMPT:-}"
COMPLETED_RUN_COUNT="${COMPLETED_RUN_COUNT:-0}"
VMSELECT_URL="${VMSELECT_URL:-}"
PARSEABLE_STS=""
PARSEABLE_PVCS=""
EXPECTED_PARSEABLE_UID=""
EXPECTED_PARSEABLE_NODE=""
EXPECTED_PARSEABLE_RESTARTS="0"
EXPECTED_LOKI_UID=""
EXPECTED_LOKI_NODE=""
EXPECTED_LOKI_RESTARTS="0"
EXPECTED_VL_UID=""
EXPECTED_VL_NODE=""
EXPECTED_VL_RESTARTS="0"
ENGINE_HEALTH_REASON=""
SATURATION_REASON=""
POLL_SECONDS="${POLL_SECONDS:-15}"
MAX_INFRA_RETRIES="${MAX_INFRA_RETRIES:-5}"

log() {
  echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') $*"
}

patch_state() {
  key="$1"
  value="$2"
  kubectl -n "$STATE_NS" patch configmap "$STATE_CONFIGMAP" --type merge \
    -p "{\"data\":{\"$key\":\"$value\"}}" >/dev/null
}

scale_load_zero() {
  kubectl -n "$HARNESS_NS" scale deployment/writer deployment/querier \
    --replicas=0 >/dev/null
}

scale_engines_zero() {
  kubectl -n "$PARSEABLE_NS" scale "statefulset/$PARSEABLE_STS" \
    --replicas=0 >/dev/null
  kubectl -n "$LOKI_NS" scale statefulset/loki --replicas=0 >/dev/null
  kubectl -n "$VL_NS" scale \
    statefulset/victorialogs-victoria-logs-single-server --replicas=0 >/dev/null
}

fail_sequence() {
  reason="$*"
  log "SEQUENCE FAILED: $reason"
  patch_state status "failed: $reason" || true
  scale_load_zero >/dev/null 2>&1 || true
  exit 1
}

interrupt_sequence() {
  log "sequence interrupted; stopping load and retaining engine data for diagnosis"
  patch_state status "interrupted" || true
  scale_load_zero >/dev/null 2>&1 || true
  exit 130
}

trap interrupt_sequence INT TERM

require_resource() {
  namespace="$1"
  resource="$2"
  kubectl -n "$namespace" get "$resource" >/dev/null 2>&1 ||
    fail_sequence "missing $namespace/$resource"
}

preflight() {
  command -v kubectl >/dev/null 2>&1 ||
    fail_sequence "kubectl is not installed in the controller image"
  command -v jq >/dev/null 2>&1 ||
    fail_sequence "jq is not installed in the controller image"
  command -v curl >/dev/null 2>&1 ||
    fail_sequence "curl is not installed in the controller image"

  if kubectl -n "$PARSEABLE_NS" get statefulset/parseable-standalone >/dev/null 2>&1; then
    PARSEABLE_STS=parseable-standalone
    PARSEABLE_PVCS='stage-volume-parseable-standalone-0 data-volume-parseable-standalone-0'
  elif kubectl -n "$PARSEABLE_NS" get statefulset/parseable >/dev/null 2>&1; then
    PARSEABLE_STS=parseable
    PARSEABLE_PVCS='parseable-data-parseable-0'
  else
    fail_sequence "missing supported Parseable StatefulSet"
  fi

  if [ -z "$VMSELECT_URL" ]; then
    for candidate in \
      'http://vmsingle-monitoring-victoria-metrics-k8s-stack.logs-bench-monitoring.svc.cluster.local:8428' \
      'http://vmsingle-vmstack-victoria-metrics-k8s-stack.benchmark-monitoring.svc.cluster.local:8428'; do
      if curl --fail --silent "$candidate/health" >/dev/null 2>&1; then
        VMSELECT_URL="$candidate"
        break
      fi
    done
  fi
  [ -n "$VMSELECT_URL" ] ||
    fail_sequence "no reachable VictoriaMetrics query endpoint"

  require_resource "$HARNESS_NS" deployment/writer
  require_resource "$HARNESS_NS" deployment/querier
  require_resource "$PARSEABLE_NS" "statefulset/$PARSEABLE_STS"
  require_resource "$LOKI_NS" statefulset/loki
  require_resource "$VL_NS" statefulset/victorialogs-victoria-logs-single-server
  log "preflight: Parseable StatefulSet=$PARSEABLE_STS; VictoriaMetrics=$VMSELECT_URL"
}

vm_query() {
  query="$1"
  curl --fail --silent --show-error --get \
    --data-urlencode "query=$query" \
    "$VMSELECT_URL/prometheus/api/v1/query" |
    jq -er '.data.result[0].value[1] // empty'
}

metric_value() {
  query="$1"
  label="$2"
  attempts=0
  while [ "$attempts" -lt 10 ]; do
    value="$(vm_query "$query" 2>/dev/null || true)"
    if [ -n "$value" ] && jq -en --arg value "$value" \
      '$value | tonumber | (isnan or isinfinite) | not' >/dev/null; then
      printf '%s\n' "$value"
      return 0
    fi
    attempts=$((attempts + 1))
    sleep "$POLL_SECONDS"
  done
  fail_sequence "VictoriaMetrics returned no usable $label metric"
}

disk_bytes() {
  namespace="$1"
  metric_value \
    "sum(kubelet_volume_stats_used_bytes{namespace=\"$namespace\"})" \
    "$namespace PVC-used-bytes"
}

write_bytes_per_second() {
  namespace="$1"
  metric_value \
    "sum(rate(container_fs_writes_bytes_total{namespace=\"$namespace\",container!=\"POD\",container!=\"disk-inspector\"}[5m]))" \
    "$namespace filesystem-write-rate"
}

within_disk_tolerance() {
  baseline="$1"
  current="$2"
  jq -en \
    --argjson baseline "$baseline" \
    --argjson current "$current" \
    --argjson absolute "$DISK_STABLE_ABS_BYTES" \
    --argjson milli "$DISK_STABLE_PERCENT_MILLI" '
      ($baseline - $current | fabs) as $change
      | ([ $absolute, ($baseline * $milli / 1000) ] | max) as $limit
      | $change <= $limit
    ' >/dev/null
}

write_rate_quiet() {
  value="$1"
  jq -en --argjson value "$value" \
    --argjson limit "$QUIET_WRITE_BYTES_PER_SECOND" \
    '$value <= $limit' >/dev/null
}

wait_for_settled_storage() {
  profile="$1"
  attempt="$2"
  prefix="${profile}_attempt_${attempt}"
  settle_start="$(date +%s)"
  earliest_check=$((settle_start + MIN_SETTLE_SECONDS))
  settle_deadline=$((settle_start + MAX_SETTLE_SECONDS))

  patch_state "${prefix}_settle_start_epoch" "$settle_start"
  patch_state status "$profile attempt $attempt: minimum ${MIN_SETTLE_SECONDS}s settling"
  log "$profile attempt $attempt: ingestion stopped; engines remain running"
  log "$profile attempt $attempt: waiting at least ${MIN_SETTLE_SECONDS}s before final stability gate"

  while [ "$(date +%s)" -lt "$earliest_check" ]; do
    sleep "$SETTLE_POLL_SECONDS"
    if ! engines_healthy; then
      log "$profile attempt $attempt: invalid during settling: $ENGINE_HEALTH_REASON"
      return 1
    fi
  done

  candidate_start=0
  parseable_base=0
  loki_base=0
  vl_base=0

  while :; do
    now="$(date +%s)"
    [ "$now" -lt "$settle_deadline" ] ||
      fail_sequence "$profile attempt $attempt did not settle within ${MAX_SETTLE_SECONDS}s"
    if ! engines_healthy; then
      log "$profile attempt $attempt: invalid during stability gate: $ENGINE_HEALTH_REASON"
      return 1
    fi

    parseable_disk="$(disk_bytes "$PARSEABLE_NS")"
    loki_disk="$(disk_bytes "$LOKI_NS")"
    vl_disk="$(disk_bytes "$VL_NS")"
    parseable_write="$(write_bytes_per_second "$PARSEABLE_NS")"
    loki_write="$(write_bytes_per_second "$LOKI_NS")"
    vl_write="$(write_bytes_per_second "$VL_NS")"

    quiet=true
    write_rate_quiet "$parseable_write" || quiet=false
    write_rate_quiet "$loki_write" || quiet=false
    write_rate_quiet "$vl_write" || quiet=false

    if [ "$candidate_start" -eq 0 ]; then
      candidate_start="$now"
      parseable_base="$parseable_disk"
      loki_base="$loki_disk"
      vl_base="$vl_disk"
      patch_state status "$profile attempt $attempt: observing 15-minute stability window"
    fi

    stable=true
    within_disk_tolerance "$parseable_base" "$parseable_disk" || stable=false
    within_disk_tolerance "$loki_base" "$loki_disk" || stable=false
    within_disk_tolerance "$vl_base" "$vl_disk" || stable=false

    if [ "$stable" != true ]; then
      log "$profile attempt $attempt: occupied bytes still changing; resetting stability window (writes B/s: Parseable=$parseable_write Loki=$loki_write VictoriaLogs=$vl_write)"
      candidate_start=0
    else
      stable_for=$((now - candidate_start))
      log "$profile attempt $attempt: stable for ${stable_for}s/${STABLE_WINDOW_SECONDS}s"
      if [ "$stable_for" -ge "$STABLE_WINDOW_SECONDS" ]; then
        measurement_epoch="$now"
        patch_state "${prefix}_measurement_epoch" "$measurement_epoch"
        patch_state "${prefix}_settle_seconds" "$((now - settle_start))"
        patch_state "${prefix}_parseable_disk_bytes" "${parseable_disk%.*}"
        patch_state "${prefix}_loki_disk_bytes" "${loki_disk%.*}"
        patch_state "${prefix}_victorialogs_disk_bytes" "${vl_disk%.*}"
        patch_state "${prefix}_parseable_write_bytes_per_second" "$parseable_write"
        patch_state "${prefix}_loki_write_bytes_per_second" "$loki_write"
        patch_state "${prefix}_victorialogs_write_bytes_per_second" "$vl_write"
        if [ "$quiet" = true ]; then
          patch_state "${prefix}_flush_compaction_state" quiescent
          log "$profile attempt $attempt: occupied bytes stable and background writes quiescent; measurement epoch=$measurement_epoch"
        else
          patch_state "${prefix}_flush_compaction_state" occupied_bytes_stable_background_writes_active
          log "$profile attempt $attempt: occupied bytes stable; background rewrites remain active and are recorded separately; measurement epoch=$measurement_epoch"
        fi
        return 0
      fi
    fi

    sleep "$SETTLE_POLL_SECONDS"
  done
}

wait_pods_gone() {
  namespace="$1"
  selector="$2"
  attempts=0
  while [ "$attempts" -lt 160 ]; do
    count="$(kubectl -n "$namespace" get pod -l "$selector" -o name 2>/dev/null |
      wc -l | tr -d ' ')"
    [ "$count" = 0 ] && return 0
    attempts=$((attempts + 1))
    sleep "$POLL_SECONDS"
  done
  return 1
}

wait_pvc_gone() {
  namespace="$1"
  name="$2"
  attempts=0
  while [ "$attempts" -lt 80 ]; do
    kubectl -n "$namespace" get pvc "$name" >/dev/null 2>&1 || return 0
    attempts=$((attempts + 1))
    sleep "$POLL_SECONDS"
  done
  return 1
}

pod_ready() {
  namespace="$1"
  selector="$2"
  kubectl -n "$namespace" get pod -l "$selector" \
    -o jsonpath='{.items[0].status.conditions[?(@.type=="Ready")].status}' \
    2>/dev/null || true
}

pod_uid() {
  namespace="$1"
  selector="$2"
  kubectl -n "$namespace" get pod -l "$selector" \
    -o jsonpath='{.items[0].metadata.uid}' 2>/dev/null || true
}

pod_node() {
  namespace="$1"
  selector="$2"
  kubectl -n "$namespace" get pod -l "$selector" \
    -o jsonpath='{.items[0].spec.nodeName}' 2>/dev/null || true
}

pod_container_restarts() {
  namespace="$1"
  selector="$2"
  container="$3"
  value="$(kubectl -n "$namespace" get pod -l "$selector" -o json |
    jq -r --arg container "$container" '
      .items[0].status.containerStatuses[]?
      | select(.name == $container)
      | .restartCount
    ' 2>/dev/null || true)"
  printf '%s\n' "${value:-0}"
}

pod_container_last_reason() {
  namespace="$1"
  selector="$2"
  container="$3"
  kubectl -n "$namespace" get pod -l "$selector" -o json |
    jq -r --arg container "$container" '
      .items[0].status.containerStatuses[]?
      | select(.name == $container)
      | .lastState.terminated.reason // empty
    ' 2>/dev/null || true
}

capture_engine_identity() {
  EXPECTED_PARSEABLE_UID="$(pod_uid "$PARSEABLE_NS" 'app.kubernetes.io/name=parseable')"
  EXPECTED_PARSEABLE_NODE="$(pod_node "$PARSEABLE_NS" 'app.kubernetes.io/name=parseable')"
  EXPECTED_PARSEABLE_RESTARTS="$(pod_container_restarts "$PARSEABLE_NS" 'app.kubernetes.io/name=parseable' parseable)"
  EXPECTED_LOKI_UID="$(pod_uid "$LOKI_NS" 'app.kubernetes.io/name=loki')"
  EXPECTED_LOKI_NODE="$(pod_node "$LOKI_NS" 'app.kubernetes.io/name=loki')"
  EXPECTED_LOKI_RESTARTS="$(pod_container_restarts "$LOKI_NS" 'app.kubernetes.io/name=loki' loki)"
  EXPECTED_VL_UID="$(pod_uid "$VL_NS" 'app.kubernetes.io/instance=victorialogs')"
  EXPECTED_VL_NODE="$(pod_node "$VL_NS" 'app.kubernetes.io/instance=victorialogs')"
  EXPECTED_VL_RESTARTS="$(pod_container_restarts "$VL_NS" 'app.kubernetes.io/instance=victorialogs' vlogs)"
}

engine_healthy() {
  label="$1"
  namespace="$2"
  selector="$3"
  expected_uid="$4"
  expected_node="$5"
  node_ready="$(kubectl get node "$expected_node" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' \
    2>/dev/null || true)"

  if [ "$node_ready" != True ]; then
    ENGINE_HEALTH_REASON="$label node $expected_node became unready"
    return 1
  fi
  return 0
}

engine_saturated() {
  namespace="$1"
  selector="$2"
  container="$3"
  expected_uid="$4"
  expected_restarts="$5"
  current_uid="$(pod_uid "$namespace" "$selector")"
  current_restarts="$(pod_container_restarts "$namespace" "$selector" "$container")"

  if [ -z "$current_uid" ] || [ "$current_uid" != "$expected_uid" ]; then
    SATURATION_REASON=pod_recreated_or_missing
    return 0
  fi
  if [ "$current_restarts" -gt "$expected_restarts" ]; then
    SATURATION_REASON="$(pod_container_last_reason "$namespace" "$selector" "$container")"
    SATURATION_REASON="${SATURATION_REASON:-container_restarted}"
    return 0
  fi
  return 1
}

record_saturation() {
  profile="$1"
  attempt="$2"
  engine="$3"
  target="$4"
  reason="$5"
  saturation_prefix="${profile}_attempt_${attempt}_${engine}_saturation"
  patch_state "${saturation_prefix}_epoch" "$(date +%s)"
  patch_state "${saturation_prefix}_rate" "$target"
  patch_state "${saturation_prefix}_reason" "$reason"
  log "$profile attempt $attempt: $engine SATURATED at target=$target reason=$reason; continuing other engines"
}

writer_loss_counts() {
  pod="$1"
  system="$2"
  LOSS_DROPPED="$(vm_query "sum(logbench_lines_dropped_total{pod=\"$pod\",system=\"$system\"})" 2>/dev/null || true)"
  LOSS_SEND_ERRORS="$(vm_query "sum(logbench_send_line_errors_total{pod=\"$pod\",system=\"$system\"})" 2>/dev/null || true)"
  LOSS_DROPPED="${LOSS_DROPPED:-0}"
  LOSS_SEND_ERRORS="${LOSS_SEND_ERRORS:-0}"

  jq -en --arg dropped "$LOSS_DROPPED" --arg errors "$LOSS_SEND_ERRORS" '
    (($dropped | tonumber) + ($errors | tonumber)) > 0
  ' >/dev/null
}

record_first_loss() {
  profile="$1"
  attempt="$2"
  engine="$3"
  target="$4"
  reason="$5"
  dropped="$6"
  send_errors="$7"
  loss_prefix="${profile}_attempt_${attempt}_${engine}_first_loss"
  patch_state "${loss_prefix}_epoch" "$(date +%s)"
  patch_state "${loss_prefix}_rate" "$target"
  patch_state "${loss_prefix}_reason" "$reason"
  patch_state "${loss_prefix}_dropped_lines" "${dropped%.*}"
  patch_state "${loss_prefix}_send_error_lines" "${send_errors%.*}"
  log "$profile attempt $attempt: $engine FIRST LOSS at target=$target reason=$reason dropped=$dropped send_errors=$send_errors"
}

engines_healthy() {
  ENGINE_HEALTH_REASON=""
  engine_healthy Parseable "$PARSEABLE_NS" \
    'app.kubernetes.io/name=parseable' \
    "$EXPECTED_PARSEABLE_UID" "$EXPECTED_PARSEABLE_NODE" || return 1
  engine_healthy Loki "$LOKI_NS" 'app.kubernetes.io/name=loki' \
    "$EXPECTED_LOKI_UID" "$EXPECTED_LOKI_NODE" || return 1
  engine_healthy VictoriaLogs "$VL_NS" \
    'app.kubernetes.io/instance=victorialogs' \
    "$EXPECTED_VL_UID" "$EXPECTED_VL_NODE" || return 1
  return 0
}

configure_writer() {
  profile="$1"
  case "$profile" in
    5k) hosts=125 ;;
    10k) hosts=250 ;;
    15k) hosts=375 ;;
    *) fail_sequence "unknown profile: $profile" ;;
  esac

  args="$(kubectl -n "$HARNESS_NS" get deployment/writer -o json |
    jq -c --arg hosts "$hosts" --arg ramp_max "$RAMP_MAX" '
      .spec.template.spec.containers[]
      | select(.name == "writer")
      | .args
      | map(
          if startswith("-hosts=") then "-hosts=" + $hosts
          elif startswith("-rampMax=") then "-rampMax=" + $ramp_max
          else .
          end
        )
    ')"
  [ -n "$args" ] && [ "$args" != "null" ] ||
    fail_sequence "writer container or args not found"

  patch="$(jq -nc --argjson args "$args" '
    {spec: {template: {spec: {containers: [{name: "writer", args: $args}]}}}}
  ')"
  kubectl -n "$HARNESS_NS" patch deployment/writer --type strategic \
    -p "$patch" >/dev/null

  configured="$(kubectl -n "$HARNESS_NS" get deployment/writer -o json |
    jq -r '.spec.template.spec.containers[]
      | select(.name == "writer")
      | .args[]
      | select(startswith("-hosts="))')"
  [ "$configured" = "-hosts=$hosts" ] ||
    fail_sequence "$profile writer cardinality patch did not stick"
  configured_max="$(kubectl -n "$HARNESS_NS" get deployment/writer -o json |
    jq -r '.spec.template.spec.containers[]
      | select(.name == "writer")
      | .args[]
      | select(startswith("-rampMax="))')"
  [ "$configured_max" = "-rampMax=$RAMP_MAX" ] ||
    fail_sequence "$profile writer ramp maximum patch did not stick"
  log "$profile writer configured: $hosts hosts x 40 apps; max=$RAMP_MAX/s"
}

fresh_engines() {
  profile="$1"
  attempt="$2"

  log "$profile attempt $attempt: stopping load and engines"
  patch_state status "$profile attempt $attempt: cleaning disks"
  scale_load_zero
  scale_engines_zero

  wait_pods_gone "$HARNESS_NS" 'app=bench' ||
    fail_sequence "$profile attempt $attempt load pods did not stop"
  wait_pods_gone "$PARSEABLE_NS" 'app.kubernetes.io/name=parseable' ||
    fail_sequence "$profile attempt $attempt Parseable did not stop"
  wait_pods_gone "$LOKI_NS" 'app.kubernetes.io/name=loki' ||
    fail_sequence "$profile attempt $attempt Loki did not stop"
  wait_pods_gone "$VL_NS" 'app.kubernetes.io/instance=victorialogs' ||
    fail_sequence "$profile attempt $attempt VictoriaLogs did not stop"

  log "$profile attempt $attempt: deleting all engine PVCs"
  for pvc in $PARSEABLE_PVCS; do
    kubectl -n "$PARSEABLE_NS" delete pvc "$pvc" \
      --ignore-not-found=true --wait=false >/dev/null
  done
  kubectl -n "$LOKI_NS" delete pvc storage-loki-0 \
    --ignore-not-found=true --wait=false >/dev/null
  kubectl -n "$VL_NS" delete pvc \
    server-volume-victorialogs-victoria-logs-single-server-0 \
    --ignore-not-found=true --wait=false >/dev/null

  for pvc in $PARSEABLE_PVCS; do
    wait_pvc_gone "$PARSEABLE_NS" "$pvc" ||
      fail_sequence "$profile attempt $attempt Parseable PVC $pvc deletion timed out"
  done
  wait_pvc_gone "$LOKI_NS" storage-loki-0 ||
    fail_sequence "$profile attempt $attempt Loki PVC deletion timed out"
  wait_pvc_gone "$VL_NS" \
    server-volume-victorialogs-victoria-logs-single-server-0 ||
    fail_sequence "$profile attempt $attempt VictoriaLogs PVC deletion timed out"

  log "$profile attempt $attempt: starting engines with new PVCs"
  kubectl -n "$PARSEABLE_NS" scale "statefulset/$PARSEABLE_STS" \
    --replicas=1 >/dev/null
  kubectl -n "$LOKI_NS" scale statefulset/loki --replicas=1 >/dev/null
  kubectl -n "$VL_NS" scale \
    statefulset/victorialogs-victoria-logs-single-server --replicas=1 >/dev/null

  attempts=0
  ready=0
  while [ "$attempts" -lt 120 ]; do
    ready=0
    [ "$(pod_ready "$PARSEABLE_NS" 'app.kubernetes.io/name=parseable')" = True ] &&
      ready=$((ready + 1))
    [ "$(pod_ready "$LOKI_NS" 'app.kubernetes.io/name=loki')" = True ] &&
      ready=$((ready + 1))
    [ "$(pod_ready "$VL_NS" 'app.kubernetes.io/instance=victorialogs')" = True ] &&
      ready=$((ready + 1))
    [ "$ready" -eq 3 ] && break
    attempts=$((attempts + 1))
    sleep "$POLL_SECONDS"
  done
  [ "$ready" -eq 3 ] ||
    fail_sequence "$profile attempt $attempt engines did not become ready"

  capture_engine_identity
  log "$profile attempt $attempt: engines ready; waiting ${BASELINE_SECONDS}s for idle baseline"
  patch_state status "$profile attempt $attempt: idle baseline"
  sleep "$BASELINE_SECONDS"
}

writer_pod() {
  kubectl -n "$HARNESS_NS" get pod -l 'role=writer' \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true
}

wait_writer_ready() {
  attempts=0
  while [ "$attempts" -lt 80 ]; do
    pod="$(writer_pod)"
    if [ -n "$pod" ]; then
      ready="$(kubectl -n "$HARNESS_NS" get pod "$pod" \
        -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' \
        2>/dev/null || true)"
      [ "$ready" = True ] && return 0
    fi
    attempts=$((attempts + 1))
    sleep "$POLL_SECONDS"
  done
  return 1
}

run_attempt() {
  profile="$1"
  attempt="$2"
  prefix="${profile}_attempt_${attempt}"
  infra_retries=0

  while :; do
    configure_writer "$profile"
    fresh_engines "$profile" "$attempt"
    invalid=false
    parseable_saturated=false
    loki_saturated=false
    victorialogs_saturated=false
    parseable_loss_seen=false
    loki_loss_seen=false
    victorialogs_loss_seen=false
    all_engines_lost=false

    if ! engines_healthy; then
      invalid=true
      invalid_reason="$ENGINE_HEALTH_REASON during idle baseline"
    fi

    if [ "$invalid" = false ]; then
      log "$profile attempt $attempt: starting querier and writer"
      patch_state current_run "$profile attempt $attempt"
      kubectl -n "$HARNESS_NS" scale deployment/querier --replicas=1 >/dev/null
      kubectl -n "$HARNESS_NS" scale deployment/writer --replicas=1 >/dev/null
      wait_writer_ready ||
        fail_sequence "$profile attempt $attempt writer did not become ready"

      start_epoch="$(date +%s)"
      expected_end=$((start_epoch + RUN_SECONDS))
      patch_state "${prefix}_start_epoch" "$start_epoch"
      patch_state status "$profile attempt $attempt: running"
      log "$profile attempt $attempt: ${START_RATE}/s to ${RAMP_MAX}/s; expected end epoch=$expected_end"

      last_stage=-1
      while :; do
        now="$(date +%s)"
        elapsed=$((now - start_epoch))
        stage=$((elapsed / 600))
        [ "$stage" -gt "$MAX_STAGE" ] && stage="$MAX_STAGE"
        if [ "$stage" -gt "$last_stage" ]; then
          last_stage="$stage"
          target=$((START_RATE + stage * RAMP_STEP))
          log "$profile attempt $attempt: stage=$stage target=$target"
        fi

        if ! engines_healthy; then
          invalid=true
          invalid_reason="$ENGINE_HEALTH_REASON during ingestion"
          break
        fi

        if [ "$parseable_saturated" = false ] &&
          engine_saturated "$PARSEABLE_NS" \
            'app.kubernetes.io/name=parseable' parseable \
            "$EXPECTED_PARSEABLE_UID" "$EXPECTED_PARSEABLE_RESTARTS"; then
          parseable_saturated=true
          record_saturation "$profile" "$attempt" parseable "$target" "$SATURATION_REASON"
          if [ "$parseable_loss_seen" = false ]; then
            parseable_loss_seen=true
            record_first_loss "$profile" "$attempt" parseable "$target" \
              "engine_saturation:$SATURATION_REASON" 0 0
          fi
        fi
        if [ "$loki_saturated" = false ] &&
          engine_saturated "$LOKI_NS" 'app.kubernetes.io/name=loki' loki \
            "$EXPECTED_LOKI_UID" "$EXPECTED_LOKI_RESTARTS"; then
          loki_saturated=true
          record_saturation "$profile" "$attempt" loki "$target" "$SATURATION_REASON"
          if [ "$loki_loss_seen" = false ]; then
            loki_loss_seen=true
            record_first_loss "$profile" "$attempt" loki "$target" \
              "engine_saturation:$SATURATION_REASON" 0 0
          fi
        fi
        if [ "$victorialogs_saturated" = false ] &&
          engine_saturated "$VL_NS" \
            'app.kubernetes.io/instance=victorialogs' vlogs \
            "$EXPECTED_VL_UID" "$EXPECTED_VL_RESTARTS"; then
          victorialogs_saturated=true
          record_saturation "$profile" "$attempt" victorialogs "$target" "$SATURATION_REASON"
          if [ "$victorialogs_loss_seen" = false ]; then
            victorialogs_loss_seen=true
            record_first_loss "$profile" "$attempt" victorialogs "$target" \
              "engine_saturation:$SATURATION_REASON" 0 0
          fi
        fi

        pod="$(writer_pod)"
        [ -n "$pod" ] ||
          fail_sequence "$profile attempt $attempt writer disappeared"

        if [ "$parseable_loss_seen" = false ] &&
          writer_loss_counts "$pod" parseable; then
          parseable_loss_seen=true
          record_first_loss "$profile" "$attempt" parseable "$target" \
            writer_delivery_loss "$LOSS_DROPPED" "$LOSS_SEND_ERRORS"
        fi
        if [ "$loki_loss_seen" = false ] &&
          writer_loss_counts "$pod" loki; then
          loki_loss_seen=true
          record_first_loss "$profile" "$attempt" loki "$target" \
            writer_delivery_loss "$LOSS_DROPPED" "$LOSS_SEND_ERRORS"
        fi
        if [ "$victorialogs_loss_seen" = false ] &&
          writer_loss_counts "$pod" victorialogs; then
          victorialogs_loss_seen=true
          record_first_loss "$profile" "$attempt" victorialogs "$target" \
            writer_delivery_loss "$LOSS_DROPPED" "$LOSS_SEND_ERRORS"
        fi

        if [ "$all_engines_lost" = false ] &&
          [ "$parseable_loss_seen" = true ] &&
          [ "$loki_loss_seen" = true ] &&
          [ "$victorialogs_loss_seen" = true ]; then
          all_engines_lost=true
          patch_state "${prefix}_all_first_losses_epoch" "$(date +%s)"
          patch_state "${prefix}_all_first_losses_rate" "$target"
          log "$profile attempt $attempt: all engines have shown first loss; continuing through the full ramp to ${RAMP_MAX}/s"
        fi

        restarts="$(kubectl -n "$HARNESS_NS" get pod "$pod" \
          -o jsonpath='{.status.containerStatuses[0].restartCount}' \
          2>/dev/null || echo 0)"
        if [ "$restarts" -gt 0 ]; then
          exit_code="$(kubectl -n "$HARNESS_NS" get pod "$pod" \
            -o jsonpath='{.status.containerStatuses[0].lastState.terminated.exitCode}' \
            2>/dev/null || true)"
          fail_sequence "$profile attempt $attempt writer restarted (exit=${exit_code:-unknown})"
        fi

        if [ "$now" -ge "$expected_end" ]; then
          patch_state "${prefix}_stop_reason" ramp_complete
          patch_state "${prefix}_stop_rate" "$target"
          break
        fi
        sleep "$POLL_SECONDS"
      done
    fi

    if [ "$invalid" = false ]; then
      scale_load_zero
      end_epoch="$(date +%s)"
      patch_state "${prefix}_end_epoch" "$end_epoch"
      patch_state status "$profile attempt $attempt: settling storage"
      if ! wait_for_settled_storage "$profile" "$attempt"; then
        invalid=true
        invalid_reason="$ENGINE_HEALTH_REASON during settling"
      fi
    fi

    if [ "$invalid" = true ]; then
      scale_load_zero
      infra_retries=$((infra_retries + 1))
      patch_state "${prefix}_outcome" invalid_infrastructure
      patch_state "${prefix}_invalid_reason" "$invalid_reason"
      patch_state "${prefix}_invalid_runs" "$infra_retries"
      patch_state status "$profile attempt $attempt: invalid; retrying clean"
      log "$profile attempt $attempt: INVALID ($invalid_reason); clean retry $infra_retries/$MAX_INFRA_RETRIES"
      [ "$infra_retries" -lt "$MAX_INFRA_RETRIES" ] ||
        fail_sequence "$profile attempt $attempt exceeded infrastructure retry limit"
      continue
    fi

    if [ "$all_engines_lost" = true ]; then
      patch_state "${prefix}_outcome" complete_with_all_first_losses
    elif [ "$parseable_saturated" = true ] ||
      [ "$loki_saturated" = true ] ||
      [ "$victorialogs_saturated" = true ]; then
      patch_state "${prefix}_outcome" complete_with_saturation
    elif [ "$parseable_loss_seen" = true ] ||
      [ "$loki_loss_seen" = true ] ||
      [ "$victorialogs_loss_seen" = true ]; then
      patch_state "${prefix}_outcome" complete_with_loss
    else
      patch_state "${prefix}_outcome" complete
    fi
    return 0
  done
}

preflight
if [ -n "$RESUME_FROM_PROFILE" ]; then
  [ -n "$RESUME_FROM_ATTEMPT" ] ||
    fail_sequence 'RESUME_FROM_ATTEMPT is required when RESUME_FROM_PROFILE is set'
  kubectl -n "$STATE_NS" get configmap "$STATE_CONFIGMAP" >/dev/null 2>&1 ||
    fail_sequence "cannot resume: missing $STATE_NS/$STATE_CONFIGMAP"
  completed="$COMPLETED_RUN_COUNT"
  patch_state completed_runs "$completed/9"
  patch_state status "resuming at $RESUME_FROM_PROFILE attempt $RESUME_FROM_ATTEMPT"
  log "preserving existing result state; resuming at $RESUME_FROM_PROFILE attempt $RESUME_FROM_ATTEMPT"
  resume_reached=false
else
  kubectl -n "$STATE_NS" delete configmap "$STATE_CONFIGMAP" \
    --ignore-not-found >/dev/null
  kubectl -n "$STATE_NS" create configmap "$STATE_CONFIGMAP" \
    --from-literal=status=initializing >/dev/null
  patch_state sequence_id "$(date -u '+%Y%m%dT%H%M%SZ')"
  patch_state sequence_start_epoch "$(date +%s)"
  patch_state planned_runs '5k-1,5k-2,5k-3,10k-1,10k-2,10k-3,15k-1,15k-2,15k-3'
  patch_state completed_runs '0/9'
  patch_state status 'starting fresh nine-run sequence'
  completed=0
  resume_reached=true
fi

for profile in 5k 10k 15k; do
  for attempt in 1 2 3; do
    if [ "$resume_reached" = false ]; then
      if [ "$profile" = "$RESUME_FROM_PROFILE" ] &&
        [ "$attempt" = "$RESUME_FROM_ATTEMPT" ]; then
        resume_reached=true
      else
        continue
      fi
    fi
    run_attempt "$profile" "$attempt"
    completed=$((completed + 1))
    patch_state completed_runs "$completed/9"
  done
done

log "all nine attempts complete; scaling down load and engines"
scale_load_zero
scale_engines_zero
patch_state sequence_end_epoch "$(date +%s)"
patch_state current_run none
patch_state status 'complete; 9/9 attempts finished; engines scaled down; monitoring running'
log "sequence complete"

