#!/bin/sh

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

PLAYGROUND_PREFIX="kueue-playground-"
TEAMS="ml nlp serving"

TOPOLOGY_HIERARCHICAL_MANIFEST="${SCRIPT_DIR}/manifests/topology-hierarchical.yaml"
TOPOLOGY_FLAT_MANIFEST="${SCRIPT_DIR}/manifests/topology-flat.yaml"

DASHBOARD_LABEL="opendatahub.io/dashboard=true"
PLAYGROUND_LABEL="kueue-playground=true"

die()
{
  echo "ERROR: $*" >&2
  exit 1
}

info()
{
  echo
  echo "==> $*" >&2
}

require_command()
{
  command -v "$1" >/dev/null 2>&1 ||
  die "'$1' is required but was not found in PATH"
}

project_name()
{
  team=$1
  printf '%s%s\n' "${PLAYGROUND_PREFIX}" "${team}"
}

check_login()
{
  info "Checking OpenShift login"

  oc whoami >/dev/null 2>&1 ||
    die "Not logged in to OpenShift. Run 'oc login' first."

  echo "Logged in as: $(oc whoami)"
  echo "Server: $(oc whoami --show-server)"
}

check_kueue()
{
  info "Checking Kueue installation"

  oc get crd clusterqueues.kueue.x-k8s.io >/dev/null 2>&1 ||
    die "Kueue does not appear to be installed: ClusterQueue CRD not found"

  oc get crd localqueues.kueue.x-k8s.io >/dev/null 2>&1 ||
    die "Kueue does not appear to be installed: LocalQueue CRD not found"

  oc get crd cohorts.kueue.x-k8s.io >/dev/null 2>&1 ||
    die "Kueue does not appear to be installed: Cohort CRD not found"

  echo "Kueue CRDs found."
}

create_project()
{
  team=$1
  project=$(project_name "${team}")

  info "Creating Project ${project}"

  if oc get project "${project}" >/dev/null 2>&1; then
    echo "Project already exists."
  else
    oc create project "${project}"
  fi

  oc label project "${project}" \
    "${DASHBOARD_LABEL}" \
    "${PLAYGROUND_LABEL}" \
    "kueue-playground/team=${team}" \
    --overwrite

}

apply_topologies()
{
  info "Applying Kueue topology"

  oc apply -f "${TOPOLOGY_HIERARCHICAL_MANIFEST}"
  oc apply -f "${TOPOLOGY_FLAT_MANIFEST}"
}

show_projects()
{
  info "Playground Projects"

  for team in ${TEAMS}; do
    project=$(project_name "${team}")

    oc get project "${project}" \
        --show-labels
  done
}

main()
{
  require_command oc
  check_manifest
  check_login
  check_kueue

  info "Creating playground Projects"

  for team in ${TEAMS}; do
    create_project "${team}"
  done

  apply_topologies
  show_projects

  echo
  echo "Kueue cohort playground deployed successfully."
}

main "$@"
