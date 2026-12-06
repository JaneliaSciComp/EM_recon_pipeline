#!/bin/bash

set -e

RUN_TIME=$(date +"%Y%m%d_%H%M%S")
# write logs under the directory the script is run from, which is usually a run directory
# containing a symbolic link to this script, rather than under the resolved git script directory
LOG_DIR="${PWD}/logs/00_review"
mkdir -p "${LOG_DIR}"
LOG_FILE="${LOG_DIR}/review_report_${RUN_TIME}.log"

usage() {
  echo "
USAGE:
  $0 --wafer-id <id> --serial-slab <id> [--serial-slab <id>] ...

Reports the review flags and resulting ingestion actions for one or more serial slabs.

OPTIONS:
  --wafer-id <id>       wafer id, e.g. 61
  --serial-slab <id>    serial slab id to report, repeat to report more than one slab

EXAMPLES:
  $0 --wafer-id 60 --serial-slab 296 --serial-slab 297
  REVIEW_STRATEGY=0 SHOW_ALL_SCANS=y $0 --wafer-id 60 --serial-slab 296
  REPORT_EXCLUDED_SCANS=y $0 --wafer-id 61 --serial-slab 10

ENVIRONMENT:
  REVIEW_STRATEGY        review strategy id (default 0)
  SHOW_ALL_SCANS         y to also list scans whose mfovs are all USE (default n)
  REPORT_EXCLUDED_SCANS  y to also report wafer-wide excluded scans, slow (default n)
"
  exit 1
}

WAFER_ID=""
SERIAL_SLABS=()

while (( $# > 0 )); do
  case "${1}" in
    --wafer-id|--serial-slab)
      if (( $# < 2 )); then
        echo "ERROR: ${1} requires a value"
        usage
      fi
      case "${1}" in
        --wafer-id) WAFER_ID="${2}" ;;
        --serial-slab) SERIAL_SLABS+=("${2}") ;;
      esac
      shift 2
      ;;
    -h|--help)
      usage
      ;;
    *)
      echo "ERROR: unknown argument '${1}'"
      usage
      ;;
  esac
done

if [[ -z "${WAFER_ID}" || ${#SERIAL_SLABS[@]} -eq 0 ]]; then
  echo "ERROR: --wafer-id and at least one --serial-slab are required"
  usage
fi

for SLAB_ID in "${SERIAL_SLABS[@]}"; do
  if [[ ! "${SLAB_ID}" =~ ^[0-9]+$ ]]; then
    echo "ERROR: serial slab id '${SLAB_ID}' is not a non-negative integer"
    usage
  fi
done

REVIEW_STRATEGY="${REVIEW_STRATEGY:-0}"
SHOW_ALL_SCANS="${SHOW_ALL_SCANS:-n}"
REPORT_EXCLUDED_SCANS="${REPORT_EXCLUDED_SCANS:-n}"

# NOTE: review_report.py derives the xlog path from the wafer id and converts the
#       serial slab ids to magc ids using the xlog, so there is no need to build the
#       path or to look the ids up in slab_info.w<wafer>.txt here

source /groups/hess/hesslab/render/bin/source_miniforge3.sh

conda activate janelia_emrp_3_12

EMRP_ROOT="/groups/hess/hesslab/render/git/EM_recon_pipeline"

export PYTHONPATH="${EMRP_ROOT}/src/python"

ARGS="${EMRP_ROOT}/src/python/janelia_emrp/msem/review_report.py"
ARGS="${ARGS} --wafer_id ${WAFER_ID}"
ARGS="${ARGS} --serial_slab ${SERIAL_SLABS[*]}"
ARGS="${ARGS} --review_strategy ${REVIEW_STRATEGY}"

case "${SHOW_ALL_SCANS}" in
  y|Y) ARGS="${ARGS} --show_all_scans" ;;
  n|N) ;;
  *) echo "ERROR: SHOW_ALL_SCANS must be 'y' or 'n'"; exit 1 ;;
esac

case "${REPORT_EXCLUDED_SCANS}" in
  y|Y) ARGS="${ARGS} --report_excluded_scans" ;;
  n|N) ;;
  *) echo "ERROR: REPORT_EXCLUDED_SCANS must be 'y' or 'n'"; exit 1 ;;
esac

echo """
On ${HOSTNAME} at ${RUN_TIME}

Running:
  python ${ARGS}

Saving output to:
  ${LOG_FILE}
""" | tee -a "${LOG_FILE}"

# shellcheck disable=SC2086
python ${ARGS} 2>&1 | tee -a "${LOG_FILE}"
