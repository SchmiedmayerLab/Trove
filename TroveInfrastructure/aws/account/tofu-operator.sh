#!/usr/bin/env bash
#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#
# Runs OpenTofu in a working copy as the provisioning role of TROVE_ENVIRONMENT (default dev):
#   ./tofu-operator.sh DIRECTORY [--setup|--policy-change --desired-policy JSON|--cluster-teardown|--close-public-access] [PEER_OPTION DIRECTORY] plan|apply|output ...
# The session lasts one hour.

set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
DIRECTORY=$(cd "${1:?directory}" && pwd -P); shift
AWS_ROOT=$(cd "$HERE/../../terraform/aws" && pwd -P)
CLUSTER_ROOT=$(cd "$HERE/../../terraform/aws-cluster" && pwd -P)
VERIFIER="$HERE/../../tools/verify_aws_runtime_plan.py"
MODE=runtime
VERIFIER_ARGS=()
if [ "$DIRECTORY" != "$AWS_ROOT" ] && [ "$DIRECTORY" != "$CLUSTER_ROOT" ]; then
  echo "Use the AWS operator wrapper with a canonical AWS configuration in its own checkout." >&2
  exit 1
fi
if [ "$DIRECTORY" = "$CLUSTER_ROOT" ]; then MODE=cluster; fi
case "${1:-}" in
  --setup|--policy-change)
    if [ "$DIRECTORY" != "$AWS_ROOT" ]; then
      echo "Infrastructure setup and policy validation require the AWS infrastructure configuration." >&2
      exit 1
    fi
    MODE="${1#--}"
    shift
    if [ "$MODE" = policy-change ]; then
      if [ "${1:-}" != --desired-policy ] || [ "$#" -lt 3 ]; then
        echo "Recovery policy changes require --desired-policy JSON for plan and apply." >&2
        exit 1
      fi
      VERIFIER_ARGS=(--desired-policy "$2")
      shift 2
    fi
    ;;
  --cluster-teardown)
    if [ "$DIRECTORY" != "$CLUSTER_ROOT" ]; then
      echo "Cluster teardown requires the AWS cluster configuration." >&2
      exit 1
    fi
    MODE=cluster-teardown
    shift
    ;;
  --close-public-access)
    if [ "$DIRECTORY" != "$CLUSTER_ROOT" ]; then
      echo "Closing public access requires the AWS cluster configuration." >&2
      exit 1
    fi
    VERIFIER_ARGS=(--close-public-access)
    shift
    ;;
esac
case "${1:-}" in
  --infrastructure-data-dir|--cluster-data-dir)
    if [[ "${TF_DATA_DIR:-}" != /* || "${2:-}" != /* || "$TF_DATA_DIR" == "$2" ]] ||
       [[ "$1" == --infrastructure-data-dir && "$DIRECTORY" != "$CLUSTER_ROOT" ]] ||
       [[ "$1" == --cluster-data-dir && "$MODE" != runtime ]] ||
       [[ "${3:-}" != plan && "${3:-}" != apply ]]; then
      echo "Use distinct absolute current and peer backend directories for the selected plan or apply." >&2
      exit 1
    fi
    VERIFIER_ARGS+=("$1" "$2")
    shift 2
    ;;
esac
if [[ ("$MODE" != runtime && "$MODE" != cluster) || ${#VERIFIER_ARGS[@]} -gt 0 ]] && [ "${1:-}" != plan ] && [ "${1:-}" != apply ]; then
  echo "The selected validation mode requires a plan or saved-plan apply." >&2
  exit 1
fi

# A saved AWS plan is checked when created and again immediately before apply.
# Each invocation runs in an operator session; plan JSON stays in memory.
if [ "$DIRECTORY" = "$AWS_ROOT" ] || [ "$DIRECTORY" = "$CLUSTER_ROOT" ]; then
  # Validation relies on the reviewed command line, without injected CLI flags.
  for VARIABLE in ${!TF_CLI_ARGS@}; do unset "$VARIABLE"; done
  case "${1:-}" in
    plan)
      PLAN=""
      NEXT_OUT=false
      TARGETS=0
      for ARGUMENT in "${@:2}"; do
        OPTION="$ARGUMENT"
        if [[ "$OPTION" == --* ]]; then OPTION="-${OPTION#--}"; fi
        case "$OPTION" in
          -target|-target=*|-target-file|-target-file=*|-exclude|-exclude=*|-exclude-file|-exclude-file=*|-destroy|-destroy=*)
            case "$MODE:$TARGETS:$OPTION" in
              cluster:0:-target=helm_release.argocd) TARGETS=1 ;;
              cluster:1:-target=terraform_data.initial_revision) TARGETS=2 ;;
              cluster-teardown:0:-destroy|cluster-teardown:0:-destroy=true) ;;
              *)
                echo "AWS plans must cover the full configuration except for reviewed Argo CD bootstrap targets." >&2
                exit 1
                ;;
            esac
            ;;
          -refresh=*)
            if [ "$OPTION" != -refresh=true ]; then
              echo "AWS infrastructure plans must refresh the existing resources." >&2
              exit 1
            fi
            ;;
        esac
        if [ "$NEXT_OUT" = true ]; then
          PLAN="$ARGUMENT"
          NEXT_OUT=false
        elif [[ "$OPTION" == -out=* ]]; then
          PLAN="${OPTION#-out=}"
        elif [ "$OPTION" = -out ]; then
          NEXT_OUT=true
        fi
      done
      if [ -z "$PLAN" ]; then
        echo "AWS infrastructure plans require -out=PLAN so the saved plan can be validated." >&2
        exit 1
      fi
      exec "$HERE/aws-operator.sh" python3 -I -B "$VERIFIER" --mode "$MODE" ${VERIFIER_ARGS[@]+"${VERIFIER_ARGS[@]}"} --operator plan \
        --configuration "$DIRECTORY" --plan-file "$PLAN" "$@"
      ;;
    apply)
      # Every apply requires a private receipt from this wrapper's planning invocation.
      if [ "$#" -ne 2 ] || [[ "$2" == -* ]]; then
        echo "AWS infrastructure apply requires a saved plan. Use plan -out=PLAN, review it, then apply PLAN." >&2
        exit 1
      fi
      exec "$HERE/aws-operator.sh" python3 -I -B "$VERIFIER" --mode "$MODE" ${VERIFIER_ARGS[@]+"${VERIFIER_ARGS[@]}"} --operator apply \
        --configuration "$DIRECTORY" --plan-file "$2"
      ;;
    destroy)
      echo "AWS removal requires an approved runtime-off or cluster-teardown saved plan, or a separately reviewed retirement." >&2
      exit 1
      ;;
    refresh)
      echo "AWS infrastructure refresh requires a saved plan. Use plan -refresh-only -out=PLAN, review it, then apply PLAN." >&2
      exit 1
      ;;
    init)
      # Initialize the local backend and providers without migrating state.
      for ARGUMENT in "${@:2}"; do
        case "$ARGUMENT" in
          -backend-config=*|-input=false|-no-color|-lockfile=readonly) ;;
          *) echo "AWS initialization accepts only non-migrating initialization options." >&2; exit 1 ;;
        esac
      done
      exec "$HERE/aws-operator.sh" tofu -chdir="$DIRECTORY" "$@" -input=false
      ;;
    output|show|validate) ;;
    providers)
      if [ "$#" -ne 1 ]; then exit 1; fi
      ;;
    state)
      case "${2:-}" in list|show|pull) ;; *) echo "AWS state mutation requires separate review." >&2; exit 1 ;; esac
      ;;
    workspace)
      case "${2:-}" in list|show) ;; *) echo "AWS workspace mutation requires separate review." >&2; exit 1 ;; esac
      ;;
    *)
      echo "Unsupported AWS operator command. Use a validated plan or an explicit ancillary read." >&2
      exit 1
      ;;
  esac
fi
exec "$HERE/aws-operator.sh" tofu -chdir="$DIRECTORY" "$@"
