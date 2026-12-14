#!/usr/bin/env bash
set -euo pipefail

SCENARIO="${1:-}"
JOB_DURATION="${JOB_DURATION:-600}"
JOB_CPU="${JOB_CPU:-250m}"
JOB_MEM="${JOB_MEM:-64Mi}"

PLAYGROUND_PREFIX="kueue-playground-"
TEAMS="ml nlp serving"
FLAT_TEAMS="a b"

playground_namespace() {
  local team="$1"

  printf '%s%s\n' "${PLAYGROUND_PREFIX}" "${team}"
}

submit_job() {
  local ns="$1"
  local name="$2"
  local cpu="${3:-${JOB_CPU}}"
  local duration="${4:-${JOB_DURATION}}"

  if kubectl get job "${name}" -n "${ns}" &>/dev/null; then
      echo "  ${ns}/${name}: already exists, skipping"
      return
  fi

  cat <<EOF | kubectl apply -f -
apiVersion: batch/v1
kind: Job
metadata:
  name: ${name}
  namespace: ${ns}
  labels:
    kueue.x-k8s.io/queue-name: default
    lab: denominator
spec:
  suspend: true
  template:
    spec:
      containers:
        - name: sleep
          image: busybox:latest
          command: ["sleep", "${duration}"]
          resources:
            requests:
              cpu: "${cpu}"
              memory: "${JOB_MEM}"
      restartPolicy: Never
EOF

  echo "  ${ns}/${name}: submitted (${cpu} cpu, ${duration}s)"
}

submit_batch() {
  local ns="$1"
  local prefix="$2"
  local count="$3"
  local cpu="${4:-${JOB_CPU}}"

  for i in $(seq 1 "${count}"); do
      submit_job "${ns}" "${prefix}-${i}" "${cpu}"
  done
}

wait_for_kueue() {
  echo "Waiting for Kueue to process workloads..."
  sleep 10
}

run_normal() {
  echo "=== Normal scenario ==="

  submit_batch "$(playground_namespace ml)" "ml-normal" 3
  submit_batch "$(playground_namespace nlp)" "nlp-normal" 1
  submit_batch "$(playground_namespace serving)" "serving-normal" 6

  wait_for_kueue
}

run_borrowing() {
  echo "=== Borrowing scenario ==="

  submit_batch "$(playground_namespace ml)" "ml-borrow" 4

  wait_for_kueue
}

run_exhaustion() {
  echo "=== Exhaustion scenario ==="

  submit_batch "$(playground_namespace ml)" "ml-exhaust" 6

  wait_for_kueue
}

run_flat() {
  echo "=== Flat scenario ==="

  submit_batch "$(playground_namespace a)" "a-flat" 3
  submit_batch "$(playground_namespace b)" "b-flat" 5

  wait_for_kueue
}

clean() {
  echo "=== Cleaning playground jobs ==="

  for team in ${TEAMS} ${FLAT_TEAMS}; do
      ns="$(playground_namespace "${team}")"

      if kubectl get namespace "${ns}" &>/dev/null; then
          echo "Cleaning jobs in ${ns}..."
          kubectl delete jobs \
              -n "${ns}" \
              -l lab=denominator \
              --ignore-not-found
      fi
  done
}

status() {
  echo "=== ClusterQueues ==="
  kubectl get clusterqueues

  echo
  echo "=== LocalQueues ==="
  for team in ${TEAMS} ${FLAT_TEAMS}; do
      ns="$(playground_namespace "${team}")"

      if kubectl get namespace "${ns}" &>/dev/null; then
          echo
          echo "--- ${ns} ---"
          kubectl get localqueues -n "${ns}"
      fi
  done

  echo
  echo "=== Workloads ==="
  kubectl get workloads -A

  echo
  echo "=== Jobs ==="
  for team in ${TEAMS} ${FLAT_TEAMS}; do
      ns="$(playground_namespace "${team}")"

      if kubectl get namespace "${ns}" &>/dev/null; then
          echo
          echo "--- ${ns} ---"
          kubectl get jobs -n "${ns}" -l lab=denominator
      fi
  done
}

usage() {
  cat <<EOF
Usage: $0 <scenario>

Scenarios:
  normal       Submit the normal workload mix
  borrowing    Add workloads that require borrowing
  exhaustion   Add workloads beyond the borrowing limit
  flat         Run the flat cohort scenario
  all          Run all scenarios
  clean        Delete playground jobs
  status       Show ClusterQueues, LocalQueues, Workloads, and Jobs

Environment variables:
  JOB_DURATION   Job duration in seconds (default: 600)
  JOB_CPU        CPU request per job (default: 250m)
  JOB_MEM        Memory request per job (default: 64Mi)
EOF
}

case "${SCENARIO}" in
  normal)
      run_normal
      ;;
  borrowing)
      run_borrowing
      ;;
  exhaustion)
      run_exhaustion
      ;;
  flat)
      run_flat
      ;;
  all)
      run_normal
      run_borrowing
      run_exhaustion
      run_flat
      ;;
  clean)
      clean
      ;;
  status)
      status
      ;;
  *)
      usage
      exit 1
      ;;
esac
