#!/bin/bash

set -e

# ----------------------------------------------------------------------------
# Parse named parameters

ARG_RENDER_WS_IP=""
ARG_STACK=""
ARG_PROJECT=""
ARG_MAX_EXECUTORS="5"
ARG_SPARK_EXEC_CORES="4"
ARG_DATASET_SUFFIX="pixel"
ARG_TIER="standard"
ARG_STACK_RESOLUTION="8,8,8"
ARG_SKIP_TIMESTAMP="false"
ARG_DISABLE_DYNAMIC="false"
ARG_DOWNSAMPLE_ONLY="false"
ARG_TRANSLATE=""

usage() {
  echo "
USAGE $0 --render-ws-ip <ip> --stack <stack> [options]
      $0 --stack <stack> --downsample-only [options]

  --render-ws-ip     internal ip of the render web service VM (e.g. 10.150.0.2),
                     required unless --downsample-only is specified
  --stack            render stack (required, e.g. w61_s070_r00_gc_bc_par_cc_asoi_3d)
  --project          render project (default: derived from the stack name,
                     e.g. w61_s070_r00_... is in w61_serial_070_to_079)
  --max-executors    2 to 500 (default: ${ARG_MAX_EXECUTORS})
  --spark-exec-cores cores per spark executor, 4, 8, or 16 (default: ${ARG_SPARK_EXEC_CORES})
  --dataset-suffix   pixel or mask (default: ${ARG_DATASET_SUFFIX}), or with --downsample-only
                     the suffix of any existing export (e.g. norm-layer-v2-mb_clahe)
  --tier             premium or standard compute tier (default: ${ARG_TIER}),
                     premium allows up to 24576mb per core instead of 7424mb
  --stack-resolution full scale x,y,z pixel resolution (default: ${ARG_STACK_RESOLUTION}),
                     only used with --downsample-only
  --skip-timestamp   reuse an existing dataset name instead of appending the run time
  --disable-dynamic  turn off spark dynamic allocation, which keeps all of the executors
                     for the whole run instead of releasing the idle ones
  --downsample-only  skip the full scale export and only build the scale pyramid for an
                     existing s0 dataset (requires s0 to exist and s1 to not exist)
  --translate        full scale x,y,z translation pixels for --downsample-only (e.g. -10631,-8197,1),
                     only needed for exports not written by N5Client (otherwise the translation
                     comes from the export's renderExport attribute, or defaults to 0,0,0)

Examples:

  $0 --render-ws-ip 10.150.0.2 --stack w61_s070_r00_gc_bc_par_cc_asoi_3d

  $0 --render-ws-ip 10.150.0.2 --stack w61_s070_r00_gc_bc_par_cc_asoi_3d \\
     --dataset-suffix mask --max-executors 10

  $0 --stack w61_s070_r00_gc_bc_par_cc_asoi_3d --downsample-only

  # build the pyramid for an older CLAHE export
  $0 --stack w61_s070_r00_gc_par_align_ic2d --downsample-only \\
     --project old/w61_serial_070_to_079 --dataset-suffix norm-layer-v2-mb_clahe

  $0 --render-ws-ip 10.150.0.2 --stack w61_s070_r00_gc_bc_par_cc_asoi_3d --tier standard
"
  exit 1
}

if (( $# < 1 )); then
  usage
fi

while [[ $# -gt 0 ]]; do
  case "${1}" in
    --render-ws-ip)
      ARG_RENDER_WS_IP="${2:?'--render-ws-ip requires a value'}"
      shift 2
      ;;
    --stack)
      ARG_STACK="${2:?'--stack requires a value'}"
      shift 2
      ;;
    --project)
      ARG_PROJECT="${2:?'--project requires a value'}"
      shift 2
      ;;
    --max-executors)
      ARG_MAX_EXECUTORS="${2:?'--max-executors requires a value'}"
      shift 2
      ;;
    --spark-exec-cores)
      ARG_SPARK_EXEC_CORES="${2:?'--spark-exec-cores requires a value'}"
      shift 2
      ;;
    --dataset-suffix)
      ARG_DATASET_SUFFIX="${2:?'--dataset-suffix requires a value'}"
      shift 2
      ;;
    --tier)
      ARG_TIER="${2:?'--tier requires a value'}"
      shift 2
      ;;
    --stack-resolution)
      ARG_STACK_RESOLUTION="${2:?'--stack-resolution requires a value'}"
      shift 2
      ;;
    --skip-timestamp)
      ARG_SKIP_TIMESTAMP="true"
      shift
      ;;
    --disable-dynamic)
      ARG_DISABLE_DYNAMIC="true"
      shift
      ;;
    --translate)
      ARG_TRANSLATE="${2:?'--translate requires a value'}"
      shift 2
      ;;
    --downsample-only)
      ARG_DOWNSAMPLE_ONLY="true"
      shift
      ;;
    *)
      echo "ERROR: unrecognized parameter '${1}'"
      usage
      ;;
  esac
done

# ----------------------------------------------------------------------------
# Validate parameters

if [ -z "${ARG_STACK}" ]; then
  echo "ERROR: --stack is required"
  usage
fi

# --downsample-only reads and writes the n5 in the bucket without contacting the render web service
if [ "${ARG_DOWNSAMPLE_ONLY}" = "false" ] && [ -z "${ARG_RENDER_WS_IP}" ]; then
  echo "ERROR: --render-ws-ip is required (unless --downsample-only is specified)"
  usage
fi

# When --project is not given, derive it from the stack name the same way
# 12_run_n5_export_batch.sh does, e.g. w61_s070_r00_gc_bc_par_cc_asoi_3d is in
# project w61_serial_070_to_079.
if [ -n "${ARG_PROJECT}" ]; then

  RENDER_PROJECT="${ARG_PROJECT}"

else

  if [[ ! "${ARG_STACK}" =~ ^([a-zA-Z0-9]+)_s([0-9]{3})_ ]]; then
    echo "ERROR: cannot derive the project because --stack does not start with" \
         "<wafer>_s<serial>_ (not '${ARG_STACK}'), use --project to specify it"
    exit 1
  fi

  WAFER="${BASH_REMATCH[1]}"
  # force base 10 so that a zero padded serial (e.g. 070) is not treated as octal
  SERIAL_NUMBER=$(( 10#${BASH_REMATCH[2]} ))
  FIRST_PROJECT_SERIAL=$(( (SERIAL_NUMBER / 10) * 10 ))
  RENDER_PROJECT=$(printf "%s_serial_%03d_to_%03d" \
                          "${WAFER}" "${FIRST_PROJECT_SERIAL}" $(( FIRST_PROJECT_SERIAL + 9 )))

fi

if [[ ! "${ARG_MAX_EXECUTORS}" =~ ^[0-9]+$ ]]; then
  echo "ERROR: --max-executors must be an integer (not '${ARG_MAX_EXECUTORS}')"
  exit 1
fi

if (( ARG_MAX_EXECUTORS < 2 )) || (( ARG_MAX_EXECUTORS > 500 )); then
  echo "ERROR: --max-executors must be between 2 and 500 (not ${ARG_MAX_EXECUTORS})"
  exit 1
fi

case "${ARG_SPARK_EXEC_CORES}" in
  4|8|16)
    ;;
  *)
    echo "ERROR: --spark-exec-cores must be 4, 8, or 16 (not '${ARG_SPARK_EXEC_CORES}')"
    exit 1
    ;;
esac

# Pixel exports draw MFOVs in reverse order of their MFOV number (e.g. m0038 tiles before m0033 tiles)
# instead of in tileId order, while tiles within an MFOV are still drawn in tileId order.
# Mask exports do not need this because the draw order does not change a mask.
# --downsample-only accepts any suffix so that the pyramid can be built for exports written by
# other tools (e.g. CLAHE exports like ..._ic2d___norm-layer-v2-mb_clahe).
case "${ARG_DATASET_SUFFIX}" in
  pixel) MASK_ARG="";             RENDER_ORDER_ARG="--reverseMfovRenderOrder" ;;
  mask)  MASK_ARG="--exportMask"; RENDER_ORDER_ARG="" ;;
  *)
    if [ "${ARG_DOWNSAMPLE_ONLY}" = "false" ]; then
      echo "ERROR: --dataset-suffix must be 'pixel' or 'mask' (not '${ARG_DATASET_SUFFIX}')," \
           "other suffixes are only supported with --downsample-only"
      exit 1
    fi
    ;;
esac

case "${ARG_TIER}" in
  premium|standard)
    ;;
  *)
    echo "ERROR: --tier must be 'premium' or 'standard' (not '${ARG_TIER}')"
    exit 1
    ;;
esac

# ----------------------------------------------------------------------------
# Derive dataset names

RUN_TIMESTAMP=$(date +"%Y%m%d-%H%M%S")

RENDER_OWNER="hess_wafers_60_61"
N5_PATH="gs://janelia-spark-test/hess_wafers_60_61_export"               # /nrs/hess/data/hess_wafers_60_61/export/hess_wafers_60_61.n5
N5_DATASET="/render/${RENDER_PROJECT}/${ARG_STACK}___${ARG_DATASET_SUFFIX}" # /render/w60_serial_360_to_369/w60_s360_r00_d20_gc_align___20250320_131555

if [ "${ARG_DOWNSAMPLE_ONLY}" = "false" ] && [ "${ARG_SKIP_TIMESTAMP}" = "false" ]; then
  if gcloud storage ls "${N5_PATH}${N5_DATASET}" 2>/dev/null | grep -q .; then
    echo "
  Note: appending run time to dataset name since ${N5_PATH}${N5_DATASET} exists"
    N5_DATASET="${N5_DATASET}_${RUN_TIMESTAMP}"
  fi
fi

# ----------------------------------------------------------------------------
# Build the spark job
#
# For the standard compute tier, the total of spark.memory.offHeap.size, spark.executor.memory
# and spark.executor.memoryOverhead must be between 1024mb and 7424mb per core.
# The premium tier raises that ceiling to 24576mb per core.
# Note that if not set, spark.executor.memoryOverhead defaults to 0.10 of spark.executor.memory.
#
# dataproc.tier is the only tier property to set.  For premium it implies the driver and
# executor compute tiers (and switches spark.dataproc.engine to lightningEngine), so setting
# those tiers as well is rejected.  Both halves of that were learned the hard way:
#   without dataproc.tier -> Premium Resource Requires Premium Tier in and above 3.0 versions.
#                            Add dataproc.tier=premium to the properties.
#   with all three        -> Driver compute tier and compute class cannot be set at the same time

# these match the per tier values in ../02_run_pipeline.sh
if [ "${ARG_TIER}" = "premium" ]; then
  SINGLE_CORE_MB=22300 # leave room for spark.executor.memoryOverhead, 22300 + 2230 = 24530 < 24576
else
  SINGLE_CORE_MB=6700  # leave room for spark.executor.memoryOverhead, 6700 + 670 = 7370 < 7424
fi

SPARK_EXEC_MEMORY_MB=$(( ARG_SPARK_EXEC_CORES * SINGLE_CORE_MB ))

# these match the dynamic allocation settings in ../02_run_pipeline.sh
if [ "${ARG_DISABLE_DYNAMIC}" = "true" ]; then
  DYNAMIC_ALLOCATION="spark.dynamicAllocation.enabled=false"
else
  DYNAMIC_ALLOCATION="spark.dynamicAllocation.enabled=true,spark.dynamicAllocation.maxExecutors=${ARG_MAX_EXECUTORS}"
  DYNAMIC_ALLOCATION="${DYNAMIC_ALLOCATION},spark.dynamicAllocation.executorIdleTimeout=120"       # default is 60
  DYNAMIC_ALLOCATION="${DYNAMIC_ALLOCATION},spark.dynamicAllocation.cachedExecutorIdleTimeout=240" # default is ?
fi

SPARK_PROPS="dataproc.tier=${ARG_TIER},spark.default.parallelism=240,spark.executor.instances=${ARG_MAX_EXECUTORS}"
SPARK_PROPS="${SPARK_PROPS},${DYNAMIC_ALLOCATION}"
SPARK_PROPS="${SPARK_PROPS},spark.executor.cores=${ARG_SPARK_EXEC_CORES},spark.executor.memory=${SPARK_EXEC_MEMORY_MB}mb"
SPARK_PROPS="${SPARK_PROPS},spark.dataproc.executor.disk.size=250g"

# set SoftRefLRUPolicyMSPerMB=0 to avoid OutOfMemory errors caused by n5-spark 4.1.0 changes (see commit message for details)
SPARK_PROPS="${SPARK_PROPS},spark.executor.extraJavaOptions=-XX:SoftRefLRUPolicyMSPerMB=0"

# The 3.0 runtime provides Spark 4.0.x on Java 21 with Scala 2.13.
# It is required (not just preferred) because render jars are now compiled for Java 21 and
# will not load on the Java 17 and Java 11 runtimes used by the 2.x and 1.x runtimes.
# see https://cloud.google.com/dataproc-serverless/docs/concepts/versions/spark-runtime-3.0
# see https://cloud.google.com/dataproc-serverless/docs/concepts/versions/dataproc-serverless-versions
SPARK_VERSION="3.0"

GS_JAR_URL="gs://janelia-spark-test/library/render-ws-spark-client-5.0.0-SNAPSHOT-standalone.jar"

if [ "${ARG_DOWNSAMPLE_ONLY}" = "true" ]; then

  # The full scale data must already be there and the pyramid must not have been started,
  # since a partial pyramid from a failed run would be skipped instead of rebuilt.
  if ! gcloud storage ls "${N5_PATH}${N5_DATASET}/s0/" 2>/dev/null | grep -q .; then
    echo "ERROR: ${N5_PATH}${N5_DATASET}/s0 does not exist"
    exit 1
  fi

  if gcloud storage ls "${N5_PATH}${N5_DATASET}/s1/" 2>/dev/null | grep -q .; then
    echo "ERROR: ${N5_PATH}${N5_DATASET}/s1 already exists, remove it before downsampling again"
    exit 1
  fi

  BATCH_ID_PREFIX="rds" # render downsample, distinguishes these runs from full exports
  CLASS="org.janelia.render.client.spark.n5.DownsampleHelper"

  ARGS="--basePathOrStorageUrl ${N5_PATH}"
  ARGS="${ARGS} --fullResolutionDataset ${N5_DATASET}/s0"
  ARGS="${ARGS} --factors 2,2,1"
  ARGS="${ARGS} --stackResolution ${ARG_STACK_RESOLUTION}"
  # Without --translate, DownsampleHelper derives the translation from the renderExport attribute
  # that N5Client wrote when it created the s0 dataset.  Exports written by other tools lack that
  # attribute, and the translation then defaults to 0,0,0, which overwrites any existing translate
  # attribute when the neuroglancer attributes are written.
  if [ -n "${ARG_TRANSLATE}" ]; then
    ARGS="${ARGS} --translate ${ARG_TRANSLATE}"
  fi

else

  BATCH_ID_PREFIX="rex" # render export
  CLASS="org.janelia.render.client.spark.n5.N5Client"

  ARGS="--baseDataUrl http://${ARG_RENDER_WS_IP}:8080/render-ws/v1"
  ARGS="${ARGS} --owner ${RENDER_OWNER} --project ${RENDER_PROJECT} --stack ${ARG_STACK}"
  ARGS="${ARGS} --n5Path ${N5_PATH} "
  ARGS="${ARGS} --n5Dataset ${N5_DATASET}"

  # block z size of 200 will be reset to (stackDeltaZ + 1) when stackDeltaZ < 200
  ARGS="${ARGS} --tileWidth 2048 --tileHeight 2048 --blockSize 1024,1024,200 --factors 2,2,1"

  #ARGS="${ARGS} --minZ 1 --maxZ ${MAX_Z}"
  # ARGS="${ARGS} --minX 84000 --maxX 94000 --minY 70000 --maxY 80000"
  ARGS="${ARGS} ${MASK_ARG} ${RENDER_ORDER_ARG}"

fi

BATCH_ID_SUFFIX=$(echo "${ARG_STACK}-${ARG_DATASET_SUFFIX}" | tr '_' '-')
BATCH_ID="${BATCH_ID_PREFIX}-${RUN_TIMESTAMP}-${BATCH_ID_SUFFIX}"
BATCH_ID="${BATCH_ID:0:63}" # batch IDs must be no more than 63 characters

echo "
Running gcloud dataproc batches submit spark with:
  project = ${RENDER_PROJECT}
  --batch=${BATCH_ID}
  --jars=${GS_JAR_URL}
  --class=${CLASS}
  --properties=${SPARK_PROPS}
  ${ARGS}
"

# use --async to return immediately
gcloud dataproc batches submit spark \
  --region=us-east4 \
  --ttl=24h \
  --jars=${GS_JAR_URL} \
  --class=${CLASS} \
  --batch=${BATCH_ID} \
  --version=${SPARK_VERSION} \
  --properties="${SPARK_PROPS}" \
  --async \
  -- \
  ${ARGS}
