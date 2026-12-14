#!/bin/bash

# ----------------------------------------------------------------------------
# Variant of ../load_data_for_03_correct_intensity_run.sh that intensity corrects the 3D aligned
# _gc_bc_par_cc_align stacks created by load_data_for_02_align_run.sh (instead of the
# stitch only _gc_bc_par_cc_aso stacks).
#
# It restores the <slab group>_cross 02_align dump(s), runs
# 03_correct_intensity/pipe.03.w6n.ic2d-align-3d.json to create the _gc_bc_par_cc_aligni stacks,
# and dumps them to the <slab group>_cross 03 slab group so that the original stitch only
# intensity corrected dumps are kept.

# These scripts live in the cross subdirectory, but the shared setup (and the paths it derives
# from SCRIPT_DIR, like GOOGLE_CLOUD_DIR) expects the pipeline directory.
SCRIPT_DIR=$(cd "$(dirname "$0")/.." && pwd)

STAGE="03_ic2d_nc4_hist_rs0p5"
SLABS_PER_RUN=10

# Pull --only-stack out of the parameters before setup_load_data_variables.sh parses the rest
# (it can come before, between, or after the other values).
ONLY_STACK_ARG=""
SETUP_ARGS=()
while (( $# > 0 )); do
  case "${1}" in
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

USAGE_OPTIONS="[--only-stack <w<wafer>_s<serial>_r<region>>]"
USAGE_DETAILS="  --only-stack  intensity correct just this one stack of the project (e.g. w61_s070_r00 for a test run),
                use the same value that was passed to load_data_for_02_align_run.sh
                (use this instead of --regions, which would change the slab group suffix)

  Examples:
    $(basename "$0") 61 70 C                            # all of the s070 to s079 stacks
    $(basename "$0") 61 70 C --only-stack w61_s070_r00  # just w61_s070_r00"

# shellcheck source=../setup_load_data_variables.sh
source "${SCRIPT_DIR}/setup_load_data_variables.sh"

if [ -n "${REGIONS_ARG}" ] && [ -n "${ONLY_STACK_ARG}" ]; then
  printf "\nExiting, use --only-stack or --regions, not both\n\n"
  exit 1
fi

PIPELINE_JSON="03_correct_intensity/pipe.03.w6n.ic2d-align-3d.json"

# These need to match the slab group names used by load_data_for_02_align_run.sh.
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
  RUN_LABEL="w${WAFER}-s${ONLY_SERIAL}-${ONLY_REGION}"

  # the single stack's 02_align cross dump
  RESTORE_PATTERN="02_align.*${RUN_SLAB_GROUP}_cross/"
  RESTORE_SELECTION="1"

  # one stack is about 1/20th of a project, see the timing notes below
  RUN_EXECUTOR_ARGS="10  4  premium  10"

else

  RUN_SLAB_GROUP="${SLAB_GROUP}"
  RUN_LABEL="w${WAFER}-s${FIRST_SERIAL}-to-s${LAST_SERIAL}"

  # The 02_align cross runs (like the 00 - 02 runs) may have been split into two 5 slab runs, so match
  # both of their slab groups (e.g. s070_to_s074_..._cross and s075_to_s079_..._cross), but not the
  # single stack --only-stack dumps (e.g. s070_r00_..._cross).
  if [ -n "${SERIAL_PATTERN}" ]; then
    RESTORE_PATTERN="02_align.*/${SERIAL_PATTERN}_to_s[0-9][0-9][0-9]_${SLAB_GROUP_SUFFIX}_cross/"
  else
    RESTORE_PATTERN="02_align.*/s${FIRST_SERIAL}_to_s[0-9][0-9][0-9]_${SLAB_GROUP_SUFFIX}_cross/"
  fi
  RESTORE_SELECTION="${ALIGN_DUMP_SELECTION}"

  RUN_EXECUTOR_ARGS="100  4  premium  100"

fi

CROSS_SLAB_GROUP="${RUN_SLAB_GROUP}_cross"
RUN_DUMP_DIR="${VM_BASE_DUMP_DIR}/${STAGE}/${PROJECT_GROUP}/${CROSS_SLAB_GROUP}"
RUN_PARMS="--stage ${STAGE} --project ${PROJECT_GROUP} --slab-group ${CROSS_SLAB_GROUP} --pattern aligni"

BATCH_NAME="ic2d-a3d-${RUN_LABEL}"

echo "
# ============================================================================
# Run $(date)

VM ${VM_LABEL}, slab group ${SLAB_GROUP}, project group ${PROJECT_GROUP}

Run file: ${RUN_FILE}

cd ${GOOGLE_CLOUD_DIR}

# -------------------------------------
# Setup VM:

# NOTE: this removes everything on the VM, so first dump anything you still need that has not been dumped
#       (e.g. a _cc_match_filtered collection created after the 01 cross creep dump).

# Remove the collections from the previous run:
${RIC_CMD} './remove-collections.sh --db match --method remove --items all'
${RIC_CMD} './remove-collections.sh --db render --method remove --items all'

# Load the 02_align cross results (for the dump directories prompt, enter: ${RESTORE_SELECTION}):
${RIC_CMD} './db-restore-collections.sh --pattern \"${RESTORE_PATTERN}\"'

# Check what is loaded (there should be _gc_bc_par_cc_align stacks):
${RIC_CMD} './list-stacks.sh'

# -------------------------------------
# Run pipeline batch job:

# These times are for the stitch only runs (see ../load_data_for_03_correct_intensity_run.sh), each layer is
# corrected separately so 3D aligned runs should take about as long:
# 400 4-core executor run  took 2 hours to complete for w61-s170-to-s179
# 200 4-core executor run  took 81 minutes to complete for w60-s410-to-s412
# 100 4-core executor runs take 3.5 to 4.5 hours to complete (w61-s000-to-s069) and  7 concurrent runs will use 2828 cores (404 cores per run)
#  50 4-core executor runs take 3 to 4.5 hours to complete (2 for r00 only s180-to-s199) and 14 concurrent runs will use 2856 cores (204 cores per run)

./02_run_pipeline.sh  ${VM_IP}  ${PIPELINE_JSON}  ${RUN_EXECUTOR_ARGS}  ${BATCH_NAME}  disableDynamic | tee -a \"${RUN_FILE}\"

# If needed, use the following to download the driver log:
./dataproc/download_driver_log.sh --batch-id ${BATCH_NAME}

# -------------------------------------
# After the run completes, save result data:

# The render collection dump takes 3 minutes for a project, dump directory is: ${RUN_DUMP_DIR}/render

# The dump will prompt for confirmation before continuing.
${DUMP_DB_CMD} render ${RUN_PARMS}'

" | tee -a "${RUN_FILE}"

echo "
Appended run information to:
  ${RUN_FILE}
"
