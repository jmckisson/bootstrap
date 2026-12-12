#!/bin/bash

set -e

# Run a command up to 3 times, waiting a little longer after each failure, for
# steps that a busy runner or Apple's servers can make fail now and then. A
# failed try shows as a warning in the run's summary. Only the command's name
# is shown, as its arguments can hold a password.
retry () {
  local attempt
  local status
  for attempt in 1 2 3; do
    if "$@"; then
      return 0
    else
      status=$?
    fi
    echo "::warning::$1 failed with exit code ${status} (attempt ${attempt} of 3)"
    if [ "$attempt" -lt 3 ]; then
      sleep $((attempt * 10))
    fi
  done
  return "$status"
}

# appdmg makes the .dmg in a temporary image it mounts at
# /Volumes/MudletInstaller. That volume is sometimes still busy when appdmg
# unmounts it; appdmg waits and tries again, but fails if the volume has gone
# by then, and cleans up after itself. Running it again is what gets past
# that. Before each run, unmount a volume and remove a .dmg that an earlier
# run may have left, if it gave up while the volume stayed busy or was killed,
# as appdmg won't write over an existing .dmg.
make_dmg () {
  local spec="$1"
  local target="$2"
  local volume
  for volume in /Volumes/MudletInstaller*; do
    if [ -d "$volume" ]; then
      hdiutil detach -force "$volume" || true
    fi
  done
  rm -f "$target"

  # TEST ONLY, not for merging: fail the first game's first try as a killed
  # appdmg would, leaving its volume mounted and a .dmg behind, so the retry
  # has to clean both up before appdmg can succeed
  local marker="${RUNNER_TEMP:-/tmp}/forced-dmg-failure-done"
  if [ ! -e "$marker" ]; then
    touch "$marker"
    echo "TEST: forcing this try to fail"
    hdiutil create -size 1m -fs HFS+ -volname MudletInstaller "${RUNNER_TEMP:-/tmp}/forced-failure.dmg"
    hdiutil attach "${RUNNER_TEMP:-/tmp}/forced-failure.dmg" -nobrowse
    ls -d /Volumes/MudletInstaller*
    touch "$target"
    return 1
  fi

  # set -e doesn't apply in here, as retry runs this in an if
  appdmg "$spec" "$target" || return
}

sign_and_notarize () {
  local appBundle="$1"
  # codesign asks Apple's timestamp service, which is sometimes unavailable
  retry codesign --force -o runtime -s "$IDENTITY" "${appBundle}"
  echo "Signed final .dmg"

  # fails the job if it can't be notarized, rather than shipping it unnotarized
  echo "Notarizing final .dmg"
  retry xcrun notarytool submit "${appBundle}" --apple-id "$APPLE_USERNAME" --password "$APPLE_PASSWORD" --team-id "$APPLE_TEAM_ID" --wait
}

sign_app_bundle () {
  local appBundle="$1"
  echo "Signing app bundle: ${appBundle}"
  codesign -s "$IDENTITY" -o runtime --timestamp "${appBundle}"
  echo "Successfully signed app bundle"

  echo "Notarizing app bundle"
  for i in {1..3}; do
    echo "Trying to notarize app bundle (attempt ${i})"
    if xcrun notarytool submit "${appBundle}" --apple-id "$APPLE_USERNAME" --password "$APPLE_PASSWORD" --team-id "$APPLE_TEAM_ID" --wait; then
      echo "Successfully notarized app bundle"
      break
    fi
  done

  echo "Stapling notarization ticket to app bundle"
  xcrun stapler staple "${appBundle}"
}


SOURCE_DIR="${GITHUB_WORKSPACE}"


# get commit date now before we check out an change into another git repository
COMMIT_DATE=$(git show -s --pretty="tformat:%cI" | cut -d'T' -f1 | tr -d '-')
YESTERDAY_DATE=$(date -v-1d '+%F' | tr -d '-')

#git clone https://github.com/Mudlet/installers.git "${BUILD_DIR}/../installers"

#cd "${BUILD_DIR}/../installers/osx"

# setup macOS keychain for code signing
if [ -n "$MACOS_SIGNING_PASS" ]; then
    KEYCHAIN=build.keychain
    security create-keychain -p travis $KEYCHAIN
    security default-keychain -s $KEYCHAIN
    security unlock-keychain -p travis $KEYCHAIN
    security set-keychain-settings -t 3600 -u $KEYCHAIN
    security import "${GITHUB_WORKSPACE}/Certificates.p12" -k $KEYCHAIN -P "$MACOS_SIGNING_PASS" -T /usr/bin/codesign
    security set-key-partition-list -S apple-tool:,apple: -s -k travis $KEYCHAIN
    export IDENTITY="Developer ID Application"
    echo "Imported identity:"
    security find-identity
    echo "----"
fi


#if [ -n "${GITHUB_REPOSITORY}" ]; then
#    mv "${BUILD_DIR}/mudletinstaller.app" "${BUILD_DIR}/${appBaseName}.app"
#else
#    mv "${BUILD_DIR}/MudletInstaller.app" "${BUILD_DIR}/${appBaseName}.app"
#fi

#./make-installer.sh "${appBaseName}.app"

# Set HOMEBREW_PREFIX, HOMEBREW_CELLAR, add correct paths to PATH
eval "$(brew shellenv)"

# QT_ROOT_DIR set by install-qt action.
if [ -n "$QT_ROOT_DIR" ]; then
    QT_DIR="$QT_ROOT_DIR"
else
    # Check if QT_DIR is already set
    if [ -z "$QT_DIR" ]; then
        echo "QT_DIR not set."
        exit 1
    fi
fi

# Check if macdeployqt is in the path
if ! command -v macdeployqt &> /dev/null
then
    echo "Error: macdeployqt could not be found in the PATH."
    exit 1
fi

if [ ! -f "macdeployqtfix.py" ]; then
  wget https://raw.githubusercontent.com/arl/macdeployqtfix/master/macdeployqtfix.py
fi

echo "macdeployqtfix downloaded to $(pwd)"

npm install -g appdmg

mkdir -p "${GITHUB_WORKSPACE}/upload/"

# Check if this is a tagged release
IS_RELEASE=false
if [[ "${GITHUB_REF}" == refs/tags/* ]]; then
  IS_RELEASE=true
  echo "=== Building for RELEASE ==="
  mkdir -p "${GITHUB_WORKSPACE}/extracted-games"
else
  echo "=== Building for regular build ==="
fi

while IFS= read -r line || [[ -n "$line" ]]; do
  gameName=$(echo "$line" | tr -cd '[:alnum:]_-')
  appBaseName="MudletInstaller"
  BUILD_DIR="${GITHUB_WORKSPACE}/build-${gameName}"

  cd "${BUILD_DIR}"

  # get the app to package
  app=$(basename "${appBaseName}.app")

  if [ -z "$app" ]; then
    echo "No MudletInstaller app folder to package given."
    echo "Usage: $(basename "$0") <MudletInstaller app folder to package>"
    exit 2
  fi
  find . -iname "${app}" -type d
  app=$(find . -iname "${app}" -type d)
  if [ -z "${app}" ]; then
    echo "error: couldn't determine location of the ./app folder"
    echo "app = ${app}"

    exit 1
  fi

  echo "Deploying ${app}"

  # Bundle in Qt libraries
  echo "Running macdeployqt"
  macdeployqt "${app}" $( [ -n "$DEBUG" ] && echo "-verbose=3" )

  # fix unfinished deployment of macdeployqt
  echo "Running macdeployqtfix"
  python ${GITHUB_WORKSPACE}/macdeployqtfix.py "${app}/Contents/MacOS/MudletInstaller" "${QT_DIR}" $( [ -n "$DEBUG" ] && echo "--verbose" )

  echo "Fixing plist entries..."
  /usr/libexec/PlistBuddy -c "Add CFBundleName string MudletInstaller" "${app}/Contents/Info.plist" || true
  /usr/libexec/PlistBuddy -c "Add CFBundleDisplayName string MudletInstaller" "${app}/Contents/Info.plist" || true

  /usr/libexec/PlistBuddy -c "Add CFBundleShortVersionString string ${shortVersion}" "${app}/Contents/Info.plist" || true
  /usr/libexec/PlistBuddy -c "Add CFBundleVersion string ${version}" "${app}/Contents/Info.plist" || true

  # Sign the app bundle if signing is configured
  if [ -n "$IDENTITY" ] && security find-identity | grep -q "$IDENTITY"; then
    echo "Signing app bundle: ${app}"
    retry codesign --deep --force -o runtime --sign "$IDENTITY" "${app}"
    echo "Successfully signed app bundle"
  fi

  # Generate final .dmg
  cd ../../
  rm -f ~/Desktop/[mM]udletInstaller-${gameName}*.dmg

  echo "PWD:"
  pwd
  echo "APP: ${app}"
  echo "BUILD_DIR: ${BUILD_DIR}"
  echo "SOURCE_DIR: ${SOURCE_DIR}"

  echo "Modifying config file..."
  cp ${SOURCE_DIR}/mudletinstaller-appdmg.json ${BUILD_DIR}

  # Modify appdmg config file according to the app file to package
  perl -pi -e "s|../source/build/.*MudletInstaller.*\\.app|${BUILD_DIR}/${app}|i" "${BUILD_DIR}/mudletinstaller-appdmg.json"
  # Update icons to the correct type
  perl -pi -e "s|../source/src/icons/.*\\.icns|${SOURCE_DIR}/mudlet.icns|i" "${BUILD_DIR}/mudletinstaller-appdmg.json"

  echo "Listing config file:"
  cat ${BUILD_DIR}/mudletinstaller-appdmg.json

  echo "Creating appdmg..."
  # Last: build *.dmg file
  retry make_dmg "${BUILD_DIR}/mudletinstaller-appdmg.json" "${HOME}/Desktop/$(basename "${app%.*}").dmg"

  if [ -n "$MACOS_SIGNING_PASS" ]; then
      sign_and_notarize "${HOME}/Desktop/${appBaseName}.dmg"
  fi

  mv "${HOME}/Desktop/${appBaseName}.dmg" "${GITHUB_WORKSPACE}/upload/${appBaseName}-${gameName}.dmg"

  # If this is a release, also copy to extracted-games with standardized naming
  if [ "$IS_RELEASE" = true ]; then
    echo "Creating release version for $gameName"
    mkdir -p "${GITHUB_WORKSPACE}/extracted-games/$gameName"
    cp "${GITHUB_WORKSPACE}/upload/${appBaseName}-${gameName}.dmg" \
       "${GITHUB_WORKSPACE}/extracted-games/$gameName/MudletInstaller-$gameName-macOS.dmg"
  fi

done < "${GITHUB_WORKSPACE}/GameList.txt"

if [ "$IS_RELEASE" = true ]; then
  echo "=== Release files created ==="
  find "${GITHUB_WORKSPACE}/extracted-games" -type f | sort
fi

{
    echo "FOLDER_TO_UPLOAD=${GITHUB_WORKSPACE}/upload"
    echo "UPLOAD_FILENAME=${appBaseName}-macOS"
} >> "$GITHUB_ENV"
DEPLOY_URL="Github artifact, see https://github.com/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"

# delete keychain just in case
if [ -n "$MACOS_SIGNING_PASS" ] && [ -n "$KEYCHAIN" ]; then
    security delete-keychain $KEYCHAIN
fi

export DEPLOY_URL