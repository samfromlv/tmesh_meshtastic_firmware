#!/bin/bash
# build-and-release.sh: Build all PlatformIO targets and collect firmware files into a flat .pio/release directory for S3 upload
set -e

RELEASE_DIR=".pio/release"

#startFromTarget='m5stack-core'
skipBuild=false
skipTargetsCheck=false
#onlyTarget="heltec-v4"
# Clean previous release dir
rm -rf "$RELEASE_DIR"
rm -rf ~/.platformio/platforms/espressif32
rm -rf ~/.platformio/packages/framework-arduinoespressif32*
mkdir -p "$RELEASE_DIR"
# Build all PlatformIO environments
# Keep local targets separate so the upstream template can be replaced on each release.
RELEASE_JSON=$(jq -s '.[0] + {targets: (map(.targets) | add)}' \
  bin/release_json_template.json bin/releases_json_extra.json)

# Group by platform so consecutive builds reuse the same toolchain/framework packages
if [ -n "$onlyTarget" ]; then
  TARGET_ROWS=$(jq -r --arg target "$onlyTarget" \
    '.targets | sort_by(.platform) | .[] | select(.board == $target) | "\(.platform)\t\(.board)"' \
    <<<"$RELEASE_JSON")
  if [ -z "$TARGET_ROWS" ]; then
    echo "Error: Target '$onlyTarget' was not found in bin/release_json_template.json or bin/releases_json_extra.json"
    exit 1
  fi
else
  TARGET_ROWS=$(jq -r '.targets | sort_by(.platform) | .[] | "\(.platform)\t\(.board)"' <<<"$RELEASE_JSON")
fi

TARGETS=$(printf '%s\n' "$TARGET_ROWS" | cut -f2)
VERSION="$($(dirname "$0")/get_version.sh)"

if [ -n "$onlyTarget" ]; then
  echo "Build target: $onlyTarget"
else
  echo "Build order (grouped by platform):"
  jq -r '.targets | sort_by(.platform) | group_by(.platform)[] | "  \(.[0].platform): \(map(.board) | join(", "))"' <<<"$RELEASE_JSON"
fi

if [ -z "$VERSION" ]; then
  echo "Error: Could not determine version from bin/get_version.sh"
  exit 1
fi

# Check that all targets exist in PlatformIO environments
MISSING_ENVS=""

if [ "$skipTargetsCheck" = true ]; then
  echo "Skipping PlatformIO environment check for targets."
else
  echo "Checking that all targets exist in PlatformIO environments..."
  checkStartFromTarget="$startFromTarget"
  for ENV in $TARGETS; do
    if [[ -n $checkStartFromTarget ]]; then
      if [[ $ENV != "$checkStartFromTarget" ]]; then
        echo "Skipping check for $ENV until we reach $checkStartFromTarget..."
        continue
      fi
      checkStartFromTarget=""
    fi
    if ! platformio run --list-targets -e "$ENV" >/dev/null 2>&1; then
      echo "Error: PlatformIO environment '$ENV' does not exist!"
      MISSING_ENVS="$MISSING_ENVS $ENV"
    else
      echo "Found PlatformIO environment '$ENV', ready to build."
    fi
  done
fi

if [ -n "$MISSING_ENVS" ]; then
  echo "\nThe following environments are missing in PlatformIO configuration:$MISSING_ENVS"
  echo "Aborting build. Please check release_json_template.json, releases_json_extra.json and platformio.ini."
  exit 1
fi

echo "Building targets one by one and cleaning up after each..."

# Read extra build flags from build-flags-extra.txt and set PLATFORMIO_BUILD_FLAGS
EXTRA_FLAGS_FILE="$(dirname "$0")/build-flags-extra.txt"
if [ -f "$EXTRA_FLAGS_FILE" ]; then
  export PLATFORMIO_BUILD_FLAGS="$(cat "$EXTRA_FLAGS_FILE")"
else
  unset PLATFORMIO_BUILD_FLAGS
fi

currentPlatform=""

while IFS=$'\t' read -r PLATFORM ENV <&3; do
  echo "Building $ENV..."

  if [ -n "$startFromTarget" ]; then
    if [ "$ENV" != "$startFromTarget" ]; then
      echo "Skipping $ENV until we reach $startFromTarget..."
      continue
    else
      echo "Starting from target $startFromTarget..."
      startFromTarget=""
    fi
  fi

  if [ "$PLATFORM" != "$currentPlatform" ]; then

    #echo "Entering platform $PLATFORM, purging espressif32 platform/framework packages..."
    #rm -rf ~/.platformio/platforms/espressif32
    #rm -rf ~/.platformio/packages/framework-arduinoespressif32*
    currentPlatform="$PLATFORM"
  fi

  if [ "$skipBuild" = true ]; then
    echo "Skipping build for $ENV, just collecting files..."
  else
    echo "Running build for $ENV..."
#if target is m5stack-core with should clean
    if [ "$ENV" = "m5stack-core" ]; then
      echo "Cleaning up m5stack-core platform..."
      rm -rf ~/.platformio/platforms/espressif32
      rm -rf ~/.platformio/packages/framework-arduinoespressif32*
    fi
    platformio run -e "$ENV"
  fi

  BUILD_DIR=".pio/build/$ENV"
  if [ -d "$BUILD_DIR" ]; then
    echo "Collecting firmware files for $ENV at version $VERSION..."
    collected_files=()
    while IFS= read -r -d '' f; do
      collected_files+=("$f")
      base=$(basename "$f")
      echo "Copying $f -> $RELEASE_DIR/$base"
      cp "$f" "$RELEASE_DIR/$base"
    done < <(find "$BUILD_DIR" -type f -name "*${VERSION}*" \
      \( -name 'firmware-*.bin' \
      -o -name 'firmware-*.uf2' \
      -o -name 'firmware-*.hex' \
      -o -name 'firmware-*.zip' \
      -o -name 'device-*.sh' \
      -o -name 'device-*.bat' \
      -o -name 'littlefs-*.bin' \
      -o -name 'bleota*bin' \
      -o -name 'Meshtastic_nRF52_factory_erase*.uf2' \
      -o -name '*.elf' \
      -o -name '*.mt.json' \
      \) -print0)

    target_zip="$BUILD_DIR/${ENV}-${VERSION}-tmesh.zip"
    if [ ${#collected_files[@]} -gt 0 ]; then
      echo "Creating per-target release archive $(basename "$target_zip")..."
      rm -f "$target_zip"
      zip -j -q "$target_zip" "${collected_files[@]}"
      base=$(basename "$target_zip")
      echo "Copying $target_zip -> $RELEASE_DIR/$base"
      cp "$target_zip" "$RELEASE_DIR/$base"
    else
      echo "No collectible files found for $ENV at version $VERSION, skipping archive creation."
    fi

    echo "Cleaning up $BUILD_DIR, keeping only firmware files..."
    find "$BUILD_DIR" -type f \
      ! \( -name 'firmware-*.bin' \
      -o -name 'firmware-*.uf2' \
      -o -name 'firmware-*.hex' \
      -o -name 'firmware-*.zip' \
      -o -name '*-tmesh.zip' \
      -o -name 'device-*.sh' \
      -o -name 'device-*.bat' \
      -o -name 'littlefs-*.bin' \
      -o -name 'bleota*bin' \
      -o -name 'Meshtastic_nRF52_factory_erase*.uf2' \
      -o -name '*.elf' \
      -o -name '*.mt.json' \
      \) -exec rm -f {} +
  fi
done 3< <(printf '%s\n' "$TARGET_ROWS")

echo "All firmware files are in $RELEASE_DIR, ready for S3 upload using bin/upload-release.sh."
