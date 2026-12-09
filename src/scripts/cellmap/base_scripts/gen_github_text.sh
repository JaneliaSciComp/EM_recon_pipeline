#!/bin/bash

set -e

# ----------------------------------------------
# Parse named parameters

# imaging_preview exports always get the "UNALIGNED PREVIEW" watermark layer,
# --water-mark adds it to other exports as well
WATERMARK_EXPORT_NAMES=("imaging_preview")

usage() {
  echo "
USAGE: $(basename "${0}") [--water-mark <export name>] ...

  --water-mark  name of an n5 export (the last part of its dataset path, e.g. v3_acquire_align___20261119_180646)
                whose neuroglancer link should also include the \"UNALIGNED PREVIEW\" watermark layer,
                repeat to watermark more than one export (imaging_preview exports are always watermarked)
  -h, --help    show this message
"
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "${1}" in
    --water-mark)
      WATERMARK_EXPORT_NAMES+=("${2:?'--water-mark requires an export name'}")
      shift 2
      ;;
    -h|--help)
      usage
      ;;
    *)
      printf "\nERROR: unrecognized parameter '%s'\n" "${1}"
      usage
      ;;
  esac
done

ABSOLUTE_SCRIPT=$(readlink -m "${0}")
SCRIPT_DIR=$(dirname "${ABSOLUTE_SCRIPT}")
source "${SCRIPT_DIR}/00_config.sh" "${TAB}"

# ----------------------------------------------
# Source Images

VOLUME_TRANSFER_INFO="${SCRIPT_DIR}/volume_transfer_info.${VOLUME_NAME}.json"
RAW_H5=$(${JQ} '.archive_root_paths.raw_h5' "${VOLUME_TRANSFER_INFO}" | sed 's/"//g')
ALIGN_H5=$(${JQ} '.cluster_root_paths.align_h5' "${VOLUME_TRANSFER_INFO}" | sed 's/"//g')

# ----------------------------------------------
# Thickness Correction paths

# .../z_corr/Z0720_07m_BR/Sec14/v4_acquire_trimmed_align/run_20210827_101623_480_z_corr/solve_20210827_104130/Zcoords.txt
STACK_Z_CORR_DIR="${RENDER_NRS_ROOT}/z_corr/${RENDER_OWNER}/${RENDER_PROJECT}/${ALIGN_STACK}"

unset Z_COORDS_FILE ALIGN_STACK_DATA

if [[ -d ${STACK_Z_CORR_DIR} ]]; then

  shopt -s nullglob
  Z_COORDS_FILES=("${STACK_Z_CORR_DIR}"/*/*/Zcoords.txt)
  shopt -u nullglob # Turn off nullglob to make sure it doesn't interfere with anything later
  FILE_COUNT=${#Z_COORDS_FILES[@]}
  if (( FILE_COUNT == 0 )); then
    echo "WARNING: no Zcoords.txt files found in ${STACK_Z_CORR_DIR}"
  elif (( FILE_COUNT == 1 )); then
    Z_COORDS_FILE=${Z_COORDS_FILES[0]}
  else
    PS3="Choose a Zcoords.txt file: "
    select Z_COORDS_FILE in "${Z_COORDS_FILES[@]}"; do
      break
    done
  fi

  if [[ -f ${Z_COORDS_FILE} ]]; then
    SOLVE_DIR=$(dirname "${Z_COORDS_FILE}")
    RUN_DIR=$(dirname "${SOLVE_DIR}")
    RUN_NAME=$(basename "${RUN_DIR}")

    CC_WITH_NEXT_HTML="cc_with_next_plot.html"
    CC_WITH_NEXT_PLOT="${RUN_DIR}/${CC_WITH_NEXT_HTML}"
    if [[ ! -f ${CC_WITH_NEXT_PLOT} ]]; then
      echo "ERROR: ${CC_WITH_NEXT_PLOT} not found"
      exit 1
    fi

    DELTA_Z_HTML="delta_z_plot.html"
    DELTA_Z_PLOT="${RUN_DIR}/${DELTA_Z_HTML}"
    if [[ ! -f ${DELTA_Z_PLOT} ]]; then
      echo "ERROR: ${DELTA_Z_PLOT} not found"
      exit 1
    fi

    BASE_PLOT_URL="http://renderer-data4.int.janelia.org:8080/z_corr_plots/${RENDER_OWNER}/${RENDER_PROJECT}/${ALIGN_STACK}/${RUN_NAME}"

    unset POOR_CC_LINK
    POOR_HTML="poor_cc_regional_data.html"
    if [[ -f ${RUN_DIR}/${POOR_HTML} ]]; then
      POOR_CC_LINK=", [poor regional cross correlation plot](${BASE_PLOT_URL}/${POOR_HTML})"
    fi
    ALIGN_STACK_DATA="[cross correlation plot](${BASE_PLOT_URL}/${CC_WITH_NEXT_HTML}), [z correction delta plot](${BASE_PLOT_URL}/${DELTA_Z_HTML})${POOR_CC_LINK}"

  fi

fi

# ----------------------------------------------
# N5 paths

# 45_spark_render_to_n5.sh:                  --n5Dataset /render/${RENDER_PROJECT}/${STACK}___${RUN_TIME}"
# 53_spark_render_intensity_corrected_n5.sh: --n5Dataset /render/${RENDER_PROJECT}/${INTENSITY_CORRECTED_STACK}___${RUN_TIME}"
# 54_spark_render_z_corr_n5.sh:              --n5Dataset /z_corr/${RENDER_PROJECT}/${INTENSITY_CORRECTED_STACK}___${RUN_TIME}"

# /nrs/cellmap/data/jrc_mus-liv-zon-2/jrc_mus-liv-zon-2.n5/render/jrc_mus_liv_zon_2/v3_acquire_align_ic___20221222_202401
# /nrs/cellmap/data/jrc_mus-liv-zon-2/jrc_mus-liv-zon-2.n5/em/fibsem-uint8

unset RENDERED_N5_PATH
shopt -s nullglob
DIRS=("${N5_PATH}"/*/"${RENDER_PROJECT}"/*/ "${N5_PATH}"/em/*/)

# remove */cc/* directories
FILTERED_DIRS=()
for DIR in "${DIRS[@]}"; do
  [[ ${DIR} != */cc/* ]] && FILTERED_DIRS+=("${DIR}")
done
DIRS=("${FILTERED_DIRS[@]}")

shopt -u nullglob # Turn off nullglob to make sure it doesn't interfere with anything later
DIR_COUNT=${#DIRS[@]}
if (( DIR_COUNT == 0 )); then
  echo "WARNING: no ${RENDER_PROJECT} project n5 directories found in ${N5_PATH}"
fi

unset RENDERED_N5_DATASETS RENDERED_N5_NG_LINKS

# approximate size in screen pixels of one 4panel view panel (with the layer side panel open),
# used to zoom the neuroglancer links out far enough to show a volume's entire xy plane
# (e.g. a 19121 x 15285 pixel jrc_mus_gut-1 imaging_preview fits with a crossSectionScale of 32)
NG_PANEL_WIDTH_PX=600
NG_PANEL_HEIGHT_PX=480

# Neuroglancer shader for a "watermark" layer that tiles the screen with red "UNALIGNED PREVIEW"
# text, added to imaging_preview (and --water-mark) links so that screenshots of them are not
# mistaken for aligned data.
# The text is drawn in screen space (gl_FragCoord), so it stays the same size at any zoom level.
WATERMARK_SHADER=$(cat <<'EOF'
const float OPACITY = 0.7;  // 0 = invisible, 1 = solid red
const float SCALE = 4.0;     // screen pixels per glyph pixel
const int N_CHARS = 23;      // length of MSG (also the horizontal tiling period)

// 3x5 glyphs, row-major, top-left = bit 14.
// "UNALIGNED PREVIEW" + 2 spaces + dash + 2 spaces
const int DASH = 0x01C0;
const int MSG[23] = int[23](
  0x5B6F, // U
  0x5FFD, // N
  0x2BED, // A
  0x4927, // L
  0x7497, // I
  0x396B, // G
  0x5FFD, // N
  0x79A7, // E
  0x6B6E, // D
  0x0000, // (space)
  0x6BA4, // P
  0x6BAD, // R
  0x79A7, // E
  0x5B6A, // V
  0x7497, // I
  0x79A7, // E
  0x5BFD, // W
  0x0000, // (space)
  0x0000, // (space)
  DASH,   // -  (two cells wide: together an 8 px long dash)
  DASH,
  0x0000, // (space)
  0x0000  // (space)
);

float textMask(vec2 p) {
  const float c = 0.8660254, s = 0.5;           // rotate 30 degrees
  vec2 q = vec2(c * p.x + s * p.y, -s * p.x + c * p.y) / SCALE;
  const vec2 period = vec2(float(N_CHARS) * 4.0, 24.0);  // in glyph pixels
  float rowIdx = floor(q.y / period.y);
  q.x += mod(rowIdx, 2.0) * 0.5 * period.x;     // stagger alternate rows
  vec2 cell = floor(mod(q, period));
  int gx = int(cell.x), gy = int(cell.y);
  if (gy > 4) return 0.0;
  int gi = gx / 4, col = gx - 4 * gi;
  int g = MSG[gi];
  if (col > 2 && g != DASH) return 0.0;         // letter spacing (dash fills it)
  int bit = 14 - ((4 - gy) * 3 + min(col, 2));  // y is up in gl_FragCoord
  return float((g >> bit) & 1);
}

void main() {
  float a = textMask(gl_FragCoord.xy) * OPACITY;
  emitRGBA(vec4(1.0, 0.0, 0.0, a));   // straight alpha: colour and alpha separate
}
EOF
)

WATERMARKED_EXPORT_NAMES=()

for RENDERED_N5_PATH in "${DIRS[@]}"; do

  # trim trailing slash
  RENDERED_N5_PATH="${RENDERED_N5_PATH%/}"

  N5_JSON="${RENDERED_N5_PATH}/attributes.json"
  if [[ ! -f ${N5_JSON} ]]; then
    echo "ERROR: ${N5_JSON} not found"
    exit 1
  fi

  RENDERED_DATA_SET="${RENDERED_N5_PATH##${N5_PATH}}"

  # jq '.translate[0]' attributes.json
  OFFSET_X=$(${JQ} '.translate[0]' "${N5_JSON}")
  OFFSET_Y=$(${JQ} '.translate[1]' "${N5_JSON}")
  OFFSET_Z=$(${JQ} '.translate[2]' "${N5_JSON}")

  PIXEL_RES_X=$(${JQ} '.pixelResolution.dimensions[0]' "${N5_JSON}")
  PIXEL_RES_Y=$(${JQ} '.pixelResolution.dimensions[1]' "${N5_JSON}")
  PIXEL_RES_Z=$(${JQ} '.pixelResolution.dimensions[2]' "${N5_JSON}")

  RES_X="${PIXEL_RES_X}e-09"
  RES_Y="${PIXEL_RES_Y}e-09"
  RES_Z="${PIXEL_RES_Z}e-09"

  NG_BASE_URL="http://renderer.int.janelia.org:8080/ng/#!"
  EXPORT_NAME=$(basename "${RENDERED_DATA_SET}")
  NG_SOURCE_NAME="${RENDER_PROJECT}%20${EXPORT_NAME}"
  NG_SOURCE_PATH=$(echo "/n5_sources/${RENDER_OWNER}/data/${VOLUME_NAME}/${VOLUME_NAME}.n5${RENDERED_DATA_SET}" | sed 's@/@%2F@g')

  # imaging_preview and --water-mark export links get an extra watermark layer (see WATERMARK_SHADER)
  # on top of the data.  The layer reads the same dataset with the same transform, but the shader
  # ignores the data and only draws the text.  jq builds the layer so that the shader is JSON escaped
  # and then URL encoded.
  unset NG_WATERMARK_LAYER
  ADD_WATERMARK="n"
  for WATERMARK_EXPORT_NAME in "${WATERMARK_EXPORT_NAMES[@]}"; do
    if [[ "${EXPORT_NAME}" == "${WATERMARK_EXPORT_NAME}" ]]; then
      ADD_WATERMARK="y"
      WATERMARKED_EXPORT_NAMES+=("${EXPORT_NAME}")
    fi
  done
  if [[ "${ADD_WATERMARK}" == "y" ]]; then
    WATERMARK_SOURCE_URL="http://renderer.int.janelia.org:8080/n5_sources/${RENDER_OWNER}/data/${VOLUME_NAME}/${VOLUME_NAME}.n5/|n5:${RENDERED_DATA_SET#/}/"
    NG_WATERMARK_LAYER=$(${JQ} -nr \
      --arg url "${WATERMARK_SOURCE_URL}" \
      --arg shader "${WATERMARK_SHADER}" \
      --argjson ox "${OFFSET_X}" --argjson oy "${OFFSET_Y}" --argjson oz "${OFFSET_Z}" \
      --argjson rx "${RES_X}" --argjson ry "${RES_Y}" --argjson rz "${RES_Z}" \
      '{
         type: "image",
         source: {
           url: $url,
           transform: {
             matrix: [[1, 0, 0, $ox], [0, 1, 0, $oy], [0, 0, 1, $oz]],
             outputDimensions: { x: [$rx, "m"], y: [$ry, "m"], z: [$rz, "m"] }
           }
         },
         tab: "rendering",
         shader: $shader,
         name: "watermark"
       } | tojson | @uri')
    # comma separating the data layer from the watermark layer
    NG_WATERMARK_LAYER="%2C${NG_WATERMARK_LAYER}"
  fi

  # Zoom out so that the entire xy plane of the volume fits in a 4panel view panel.
  # crossSectionScale is the number of canonical voxels (the smallest global dimension,
  # here the pixel resolution) per screen pixel, so it is the larger of the volume's
  # width and height divided by the panel size in screen pixels (rounded up).
  # neuroglancer only accepts crossSectionScale when the global "dimensions" are also
  # given (without them the link fails to parse), so both are added together.
  # The position is the center of the volume (offset + half its size in each dimension).
  # If the s0 dataset size is not available, the link is left at the default full resolution zoom.
  unset NG_ZOOM_STATE
  S0_JSON="${RENDERED_N5_PATH}/s0/attributes.json"
  if [[ -f ${S0_JSON} ]]; then
    VOLUME_WIDTH=$(${JQ} '.dimensions[0]' "${S0_JSON}")
    VOLUME_HEIGHT=$(${JQ} '.dimensions[1]' "${S0_JSON}")
    VOLUME_DEPTH=$(${JQ} '.dimensions[2]' "${S0_JSON}")
    CENTER=$(awk -v ox="${OFFSET_X}" -v oy="${OFFSET_Y}" -v oz="${OFFSET_Z}" \
                 -v w="${VOLUME_WIDTH}" -v h="${VOLUME_HEIGHT}" -v d="${VOLUME_DEPTH}" \
                 'BEGIN { printf "%s%%2C%s%%2C%s", ox + w / 2, oy + h / 2, oz + d / 2 }')
    CROSS_SECTION_SCALE=$(awk -v w="${VOLUME_WIDTH}" -v h="${VOLUME_HEIGHT}" \
                              -v rx="${PIXEL_RES_X}" -v ry="${PIXEL_RES_Y}" -v rz="${PIXEL_RES_Z}" \
                              -v pw="${NG_PANEL_WIDTH_PX}" -v ph="${NG_PANEL_HEIGHT_PX}" '
      BEGIN {
        canonical = rx; if (ry < canonical) canonical = ry; if (rz < canonical) canonical = rz
        scale_w = (w * rx / canonical) / pw
        scale_h = (h * ry / canonical) / ph
        scale = (scale_w > scale_h) ? scale_w : scale_h
        rounded = int(scale); if (rounded < scale) rounded++
        print (rounded < 1) ? 1 : rounded
      }')
    NG_ZOOM_STATE="%22dimensions%22%3A%7B"
    NG_ZOOM_STATE="${NG_ZOOM_STATE}%22x%22%3A%5B${RES_X}%2C%22m%22%5D%2C"
    NG_ZOOM_STATE="${NG_ZOOM_STATE}%22y%22%3A%5B${RES_Y}%2C%22m%22%5D%2C"
    NG_ZOOM_STATE="${NG_ZOOM_STATE}%22z%22%3A%5B${RES_Z}%2C%22m%22%5D%7D%2C"
    NG_ZOOM_STATE="${NG_ZOOM_STATE}%22position%22%3A%5B${CENTER}%5D%2C"
    NG_ZOOM_STATE="${NG_ZOOM_STATE}%22crossSectionScale%22%3A${CROSS_SECTION_SCALE}%2C"
  else
    echo "WARNING: ${S0_JSON} not found, so the ${EXPORT_NAME} neuroglancer link is not zoomed out" >&2
  fi

  NG_QUERY_STRING="%7B${NG_ZOOM_STATE}%22layers%22%3A%5B%7B%22type%22%3A%22image%22%2C%22source%22%3A%7B"
  NG_QUERY_STRING="${NG_QUERY_STRING}%22url%22%3A%22n5%3A%2F%2Fhttp%3A%2F%2Frenderer.int.janelia.org%3A8080${NG_SOURCE_PATH}%22%2C"
  NG_QUERY_STRING="${NG_QUERY_STRING}%22transform%22%3A%7B%22matrix%22%3A%5B"
  NG_QUERY_STRING="${NG_QUERY_STRING}%5B1%2C0%2C0%2C${OFFSET_X}%5D%2C"
  NG_QUERY_STRING="${NG_QUERY_STRING}%5B0%2C1%2C0%2C${OFFSET_Y}%5D%2C"
  NG_QUERY_STRING="${NG_QUERY_STRING}%5B0%2C0%2C1%2C${OFFSET_Z}%5D%5D%2C"
  NG_QUERY_STRING="${NG_QUERY_STRING}%22outputDimensions%22%3A%7B"
  NG_QUERY_STRING="${NG_QUERY_STRING}%22x%22%3A%5B${RES_X}%2C%22m%22%5D%2C"
  NG_QUERY_STRING="${NG_QUERY_STRING}%22y%22%3A%5B${RES_Y}%2C%22m%22%5D%2C"
  NG_QUERY_STRING="${NG_QUERY_STRING}%22z%22%3A%5B${RES_Z}%2C%22m%22%5D%7D%7D%7D%2C"
  NG_QUERY_STRING="${NG_QUERY_STRING}%22tab%22%3A%22source%22%2C%22name%22%3A%22${NG_SOURCE_NAME}%22%7D${NG_WATERMARK_LAYER}%5D%2C"
  NG_QUERY_STRING="${NG_QUERY_STRING}%22selectedLayer%22%3A%7B"
  NG_QUERY_STRING="${NG_QUERY_STRING}%22layer%22%3A%22${NG_SOURCE_NAME}%22%7D%2C%22layout%22%3A%224panel%22%7D"

  NG_LINK="[${EXPORT_NAME}](${NG_BASE_URL}${NG_QUERY_STRING})"

  DATASET_AND_OFFSET="-d ${RENDERED_DATA_SET} -o ${OFFSET_X},${OFFSET_Y},${OFFSET_Z}"
  if [ -z "${RENDERED_N5_DATASETS}" ]; then
    RENDERED_N5_DATASETS=$(printf "  -i %s\n\n    %s" "${N5_PATH}" "${DATASET_AND_OFFSET}")
    RENDERED_N5_NG_LINKS="${NG_LINK}"
  elif [[ "${RENDERED_DATA_SET}" != /cc/* ]]; then
    RENDERED_N5_DATASETS=$(printf "%s\n    %s" "${RENDERED_N5_DATASETS}" "${DATASET_AND_OFFSET}")
    RENDERED_N5_NG_LINKS=$(printf "%s\n  * %s" "${RENDERED_N5_NG_LINKS}" "${NG_LINK}")
  fi

done

# warn about --water-mark names that did not match an export (e.g. a typo),
# skipping the default imaging_preview name since many volumes do not have one
for WATERMARK_EXPORT_NAME in "${WATERMARK_EXPORT_NAMES[@]:1}"; do
  if [[ ! " ${WATERMARKED_EXPORT_NAMES[*]} " == *" ${WATERMARK_EXPORT_NAME} "* ]]; then
    echo "WARNING: --water-mark ${WATERMARK_EXPORT_NAME} does not match any export in ${N5_PATH}" >&2
  fi
done

VIEW_URL="http://em-services-1.int.janelia.org:8080/render-ws/view"
VIEW_STACKS_URL="${VIEW_URL}/stacks.html"
VIEW_PME_URL="${VIEW_URL}/point-match-explorer.html"

STACK_DATA_URL="http://em-services-1.int.janelia.org:8080/render-ws/v1/owner/${RENDER_OWNER}/project/${RENDER_PROJECT}/stack/${ACQUIRE_TRIMMED_STACK}"

FOUND_ATS=$(curl -s "${STACK_DATA_URL}" | ${JQ} -r '.[].stack' 2>/dev/null | grep -c "${ACQUIRE_TRIMMED_STACK}" || true)
if (( FOUND_ATS == 0 )); then
  STACK_AND_MATCH_PARAMS=""
else
  STACK_AND_MATCH_PARAMS="&renderStack=${ACQUIRE_TRIMMED_STACK}&matchOwner=${RENDER_OWNER}&matchCollection=${MATCH_COLLECTION}"
fi

VIEW_STACK_PARAMS="renderStackOwner=${RENDER_OWNER}&renderStackProject=${RENDER_PROJECT}&dynamicRenderHost=renderer.int.janelia.org%3A8080&catmaidHost=renderer-catmaid.int.janelia.org%3A8000"
VIEW_PME_PARAMS="${VIEW_STACK_PARAMS}${STACK_AND_MATCH_PARAMS}&renderDataHost=em-services-1.int.janelia.org%3A8080"

echo "
## Filesystem Paths

\`\`\`bash
Source Images:
  ${RAW_H5}
  ${ALIGN_H5}
               
Alignment Prep:
  ${SCRIPT_DIR}

N5 Volumes:
${RENDERED_N5_DATASETS}
\`\`\`

## Render Data

\`\`\`json
{
  \"owner\": \"${RENDER_OWNER}\", 
  \"project\" : \"${RENDER_PROJECT}\", 
  \"stack\" : \"${ACQUIRE_TRIMMED_STACK}\", 
  \"matchCollection\" : \"${MATCH_COLLECTION}\"
}
\`\`\`
* render links: [project stacks](${VIEW_STACKS_URL}?${VIEW_STACK_PARAMS}), [restart tiles](${STACK_DATA_URL}/resolvedTiles?groupId=restart), [point match explorer](${VIEW_PME_URL}?${VIEW_PME_PARAMS})
* ${ALIGN_STACK} data: ${ALIGN_STACK_DATA}
* neuroglancer links:
  * ${RENDERED_N5_NG_LINKS}


## Notes

* [volume_transfer_info](https://github.com/JaneliaSciComp/EM_recon_pipeline/blob/main/src/resources/transfer_info/${RENDER_OWNER}/volume_transfer_info.${VOLUME_NAME}.json)

## XZ View of imaging_preview

* TODO: after imaging is done, replace this with screenshot of neuroglancer XZ view that includes volume name and coordinates
"
