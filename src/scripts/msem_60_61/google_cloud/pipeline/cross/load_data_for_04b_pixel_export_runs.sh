#!/bin/bash

# ----------------------------------------------------------------------------
# Variant of ../load_data_for_04b_pixel_export_runs.sh that exports the render 3D aligned and
# intensity corrected _gc_bc_par_cc_aligni stacks created by load_data_for_03_correct_intensity_run.sh
# (instead of the SOFIMA path's _asoi_3d stacks).
#
# The render solve already aligned these stacks in 3D, so there is no 04 layer-as-tile step and the
# VM is set up by restoring the <slab group>_cross 03 dump.  The exports are written next to the
# others in the project group, as <stack>___pixel (e.g. w61_s070_r00_gc_bc_par_cc_aligni___pixel).

# These scripts live in the cross subdirectory, but the shared setup (and the paths it derives
# from SCRIPT_DIR, like GOOGLE_CLOUD_DIR) expects the pipeline directory.
SCRIPT_DIR=$(cd "$(dirname "$0")/.." && pwd)

STAGE="04b_pixel_export"
SLABS_PER_RUN=10

# the 03 cross stage these stacks come from (see load_data_for_03_correct_intensity_run.sh)
SOURCE_STAGE="03_ic2d_nc4_hist_rs0p5"

# Pull --downsample-only and --only-stack out of the parameters before setup_load_data_variables.sh
# parses the rest (they can come before, between, or after the other values).
ARG_DOWNSAMPLE_ONLY="false"
ONLY_STACK_ARG=""
SETUP_ARGS=()
while (( $# > 0 )); do
  case "${1}" in
    --downsample-only)
      ARG_DOWNSAMPLE_ONLY="true"
      shift
      ;;
    --only-stack)
      if [ -z "${2:-}" ]; then
        printf "\nExiting, --only-stack requires a value (e.g. w61_s070_r00)\n\n"
        exit 1
      fi
      ONLY_STACK_ARG="${2}"
      shift 2
      ;;
    *)
      SETUP_ARGS+=("${1}")
      shift
      ;;
  esac
done
set -- ${SETUP_ARGS[@]+"${SETUP_ARGS[@]}"}

USAGE_OPTIONS="[--only-stack <w<wafer>_s<serial>_r<region>>] [--downsample-only]"
USAGE_DETAILS="  --only-stack       export just this one stack of the project (e.g. w61_s070_r00 for a test run),
                     use the same value that was passed to load_data_for_03_correct_intensity_run.sh
                     (use this instead of --regions)
  --downsample-only  build the pyramids for exports that do not have an s1 yet

  Examples:
    $(basename "$0") 61 70 C                                                # all of the s070 to s079 stacks
    $(basename "$0") 61 70 C --only-stack w61_s070_r00                      # just w61_s070_r00
    $(basename "$0") 61 70 C --only-stack w61_s070_r00 --downsample-only    # its pyramid"

# shellcheck source=../setup_load_data_variables.sh
source "${SCRIPT_DIR}/setup_load_data_variables.sh"

if [ -n "${REGIONS_ARG}" ] && [ -n "${ONLY_STACK_ARG}" ]; then
  printf "\nExiting, use --only-stack or --regions, not both\n\n"
  exit 1
fi

# NOTE: unlike the other load scripts, this one asks the VM which stacks exist instead of just
#       printing instructions, so the VM must be running with the 03 cross data already loaded.

RENDER_OWNER="hess_wafers_60_61"

# only the render 3D aligned and intensity corrected stacks are exported
EXPORT_STACK_SUFFIX="_gc_bc_par_cc_aligni"

# These need to match the slab group names used by load_data_for_03_correct_intensity_run.sh.
if [ -n "${ONLY_STACK_ARG}" ]; then

  if [[ ! "${ONLY_STACK_ARG}" =~ ^w([0-9]+)_s([0-9]{3})_(r[0-9]{2})$ ]]; then
    printf "\nExiting, --only-stack '%s' is not w<wafer>_s<serial>_r<region> (e.g. w61_s070_r00)\n\n" \
           "${ONLY_STACK_ARG}"
    exit 1
  fi

  ONLY_WAFER="${BASH_REMATCH[1]}"
  ONLY_SERIAL="${BASH_REMATCH[2]}"
  ONLY_REGION="${BASH_REMATCH[3]}"
  ONLY_SERIAL_NUMBER=$(( 10#${ONLY_SERIAL} ))

  if [ "${ONLY_WAFER}" != "${WAFER}" ] ||
     (( ONLY_SERIAL_NUMBER < 10#${FIRST_SERIAL} )) || (( ONLY_SERIAL_NUMBER > 10#${LAST_SERIAL} )) ||
     [[ " ${SLAB_REGIONS[*]} " != *" ${ONLY_REGION} "* ]]; then
    printf "\nExiting, --only-stack %s is not one of the w%s s%s to s%s (%s) stacks of this run\n\n" \
           "${ONLY_STACK_ARG}" "${WAFER}" "${FIRST_SERIAL}" "${LAST_SERIAL}" "${SLAB_REGIONS[*]}"
    exit 1
  fi

  RUN_SLAB_GROUP="s${ONLY_SERIAL}_${ONLY_REGION}_${SLAB_GROUP_SUFFIX}"
  EXPORT_STACK_PATTERN="^${ONLY_STACK_ARG}${EXPORT_STACK_SUFFIX}\$"
  DRIVER_LOG_PATTERN="$(echo "${ONLY_STACK_ARG}${EXPORT_STACK_SUFFIX}" | tr '_' '-')-pixel"

else

  RUN_SLAB_GROUP="${SLAB_GROUP}"
  EXPORT_STACK_PATTERN="${EXPORT_STACK_SUFFIX}\$"
  DRIVER_LOG_PATTERN="w${WAFER}-s${FIRST_SERIAL}-r00-.*-aligni-pixel"

fi

RESTORE_PATTERN="${SOURCE_STAGE}.*/${RUN_SLAB_GROUP}_cross/"

# keep this in sync with N5_PATH in ../11_run_n5_export.sh
N5_EXPORT_URL="gs://janelia-spark-test/hess_wafers_60_61_export/render/${PROJECT_GROUP}"

# --------------
# These times are for the SOFIMA path's _asoi_3d exports (see ../load_data_for_04b_pixel_export_runs.sh):
#
# Pixel Jobs:
#    5 executors for w61 r00 regions take 4.5 to 6.5 hours (up to 12 hours for some s000 to s069 regions)
#    5 executors for w61 r01 regions take 1 to 3 hours
#   75 executors for w60 r00 regions take 1.4 hours (w60-s410-to-s412)
#
# Pixel Downsample Jobs:
#   25 executors for w61 r00 regions take 20 minutes
MAX_EXECUTORS=5

# ----------------------------------------------------------------------------
# Ask the VM which stacks need a job
#
# The stackIds web service is used instead of ./list-stacks.sh because list-stacks.sh prompts
# for a project when more than one is loaded, which would hang this script.

STACK_IDS_URL="http://localhost:8080/render-ws/v1/owner/${RENDER_OWNER}/project/${PROJECT_GROUP}/stackIds"

printf "\nasking %s for %s ...\n" "${VM_LABEL}" "${STACK_IDS_URL}"

# Only curl runs on the VM.  The json is parsed here instead of piping to jq in the container
# because run_in_container.sh returns the remote command's exit status, so anything that fails
# out there (e.g. a missing jq) looks the same as an unreachable VM.
#
# Command substitution (instead of a pipe into the loop below) keeps that exit status.
STACK_IDS_JSON=$("${GOOGLE_CLOUD_DIR}/run_in_container.sh" --vm "${VM_LETTER}" \
                   --command "curl -s \"${STACK_IDS_URL}\"")
QUERY_EXIT_CODE=$?

if (( QUERY_EXIT_CODE != 0 )); then
  printf "\nExiting, could not reach %s (exit code %d)\n\n" "${VM_LABEL}" "${QUERY_EXIT_CODE}"
  exit 1
fi

# run_in_container.sh allocates a pseudo terminal, so strip the carriage returns it adds
ALL_STACKS=$(printf '%s' "${STACK_IDS_JSON}" | tr -d '\r' | jq -r '.[].stack' 2>/dev/null)

if [ -z "${ALL_STACKS}" ]; then
  printf "\nExiting, could not parse a stack list out of the %s response:\n\n%s\n\n" \
         "${VM_LABEL}" "${STACK_IDS_JSON}"
  exit 1
fi

CANDIDATE_STACKS=()
while IFS= read -r STACK_NAME; do
  if [ -n "${STACK_NAME}" ]; then
    CANDIDATE_STACKS+=("${STACK_NAME}")
  fi
done < <(printf '%s\n' "${ALL_STACKS}" | grep -E "${EXPORT_STACK_PATTERN}" | sort)

if (( ${#CANDIDATE_STACKS[@]} == 0 )); then
  printf "\nExiting, no stacks matching %s found in %s on %s, restore them with:\n\n" \
         "${EXPORT_STACK_PATTERN}" "${PROJECT_GROUP}" "${VM_LABEL}"
  printf "  cd %s\n" "${GOOGLE_CLOUD_DIR}"
  printf "  %s './db-restore-collections.sh --pattern \"%s\"'\n\n" "${RIC_CMD}" "${RESTORE_PATTERN}"
  exit 1
fi

# ----------------------------------------------------------------------------
# For downsample only runs, drop the stacks whose pyramids were already built
#
# 11_run_n5_export.sh refuses to downsample when s1 exists, and the submissions below are
# chained with &&, so one already downsampled stack would stop all of the ones after it.
#
# Each dataset is checked individually rather than with one wildcard listing of the project
# group, which would return every export in it.

EXPORT_STACKS=()

if [ "${ARG_DOWNSAMPLE_ONLY}" = "true" ]; then

  printf "\nchecking for datasets that already have an s1 ...\n"

  for STACK in "${CANDIDATE_STACKS[@]}"; do
    if gcloud storage ls "${N5_EXPORT_URL}/${STACK}___pixel/s1/" 2>/dev/null | grep -q .; then
      printf "  skipping %s because its s1 already exists\n" "${STACK}"
    else
      EXPORT_STACKS+=("${STACK}")
    fi
  done

  if (( ${#EXPORT_STACKS[@]} == 0 )); then
    printf "\nExiting, every %s stack in %s already has an s1\n\n" \
           "${EXPORT_STACK_PATTERN}" "${PROJECT_GROUP}"
    exit 1
  fi

  printf "\nfound %d stack(s) to downsample:\n" "${#EXPORT_STACKS[@]}"

else

  EXPORT_STACKS=("${CANDIDATE_STACKS[@]}")

  printf "\nfound %d stack(s) to export:\n" "${#EXPORT_STACKS[@]}"

fi

printf "  %s\n" "${EXPORT_STACKS[@]}"

# ----------------------------------------------------------------------------
# Build one line that submits an export job for each stack
#
# 11_run_n5_export.sh submits with --async and returns immediately, so the sleeps simply
# space out the submissions.  Using && means a failed submission stops the ones after it.

if [ "${ARG_DOWNSAMPLE_ONLY}" = "true" ]; then
  RUN_DESCRIPTION="downsample"
else
  RUN_DESCRIPTION="export"
fi

BATCH_EXPORT_CMD=""
for STACK in "${EXPORT_STACKS[@]}"; do
  EXPORT_CMD="./11_run_n5_export.sh --render-ws-ip ${VM_IP} --stack ${STACK} --max-executors ${MAX_EXECUTORS} --dataset-suffix pixel --disable-dynamic"
  if [ "${ARG_DOWNSAMPLE_ONLY}" = "true" ]; then
    EXPORT_CMD="${EXPORT_CMD} --downsample-only"
  fi
  if [ -z "${BATCH_EXPORT_CMD}" ]; then
    BATCH_EXPORT_CMD="${EXPORT_CMD}"
  else
    BATCH_EXPORT_CMD="${BATCH_EXPORT_CMD} && sleep 10 && ${EXPORT_CMD}"
  fi
done

echo "
# ============================================================================
# Run $(date)

VM ${VM_LABEL}, slab group ${SLAB_GROUP}, project group ${PROJECT_GROUP}

Run file: ${RUN_FILE}

cd ${GOOGLE_CLOUD_DIR}

# -------------------------------------
# Setup VM:

# To setup a new VM, restore the 03 cross results with:
#   ${RIC_CMD} './db-restore-collections.sh --pattern \"${RESTORE_PATTERN}\"'

# -------------------------------------
# Run ${RUN_DESCRIPTION} jobs:

# Submits ${#EXPORT_STACKS[@]} ${RUN_DESCRIPTION} jobs, one for each ${EXPORT_STACK_SUFFIX} stack, with ${MAX_EXECUTORS} executors each.
${BATCH_EXPORT_CMD}

# -------------------------------------
# If needed, download the driver log for one of the export jobs:

# export batch ids are rex-<launch-time>-<stack name with dashes>-pixel,
# so a pattern is enough to find the most recent one
./dataproc/download_driver_log.sh --batch-id '${DRIVER_LOG_PATTERN}'

" | tee -a "${RUN_FILE}"

echo "
Appended run information to:
  ${RUN_FILE}
"
