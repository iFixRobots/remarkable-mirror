#!/bin/zsh

set -euo pipefail

script_directory=${0:A:h}
repository_root=${script_directory:h}
developer_directory=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
derived_data_path=${DERIVED_DATA_PATH:-${repository_root}/tmp/mirror/test-derived}
project_path=${repository_root}/mirror/macos/ReMarkableMirror.xcodeproj

default_files_loopback=${repository_root}/tmp/mirror/files-loopback/rmmirror-files-loopback.so
files_loopback_path=${RMMIRROR_FILES_LOOPBACK_PATH:-${default_files_loopback}}
if [[ -f "${files_loopback_path}" && -z "${RMMIRROR_FILES_LOOPBACK_SHA256:-}" ]]; then
    files_loopback_sha256=$(shasum -a 256 "${files_loopback_path}" | awk '{print $1}')
else
    files_loopback_sha256=${RMMIRROR_FILES_LOOPBACK_SHA256:-}
fi

contract_helpers=${repository_root}/scripts/lib/RemarkableMacPrerequisiteContract.zsh
contract_path=${repository_root}/mirror/agent/deploy/rmmirror-prerequisites.env
xovi_archive_path=${RMMIRROR_XOVI_ARCHIVE_PATH:-}
if [[ -z "${xovi_archive_path}" && -f "${contract_helpers}" && -f "${contract_path}" ]]; then
    source "${contract_helpers}"
    xovi_release=$(rmmirror_contract_value "${contract_path}" RMMIRROR_XOVI_RELEASE || true)
    if [[ -n "${xovi_release}" ]]; then
        candidate_xovi="${repository_root}/tmp/mirror/xovi-${xovi_release}/xovi-aarch64.tar.gz"
        if [[ -f "${candidate_xovi}" ]]; then
            xovi_archive_path=${candidate_xovi}
        fi
    fi
fi

export CONFIGURATION=Debug
export DERIVED_DATA_PATH=${derived_data_path}
export RMMIRROR_FILES_LOOPBACK_PATH=${files_loopback_path}
export RMMIRROR_FILES_LOOPBACK_SHA256=${files_loopback_sha256}
export RMMIRROR_XOVI_ARCHIVE_PATH=${xovi_archive_path}

# XCTest with TEST_HOST builds the app target and test bundle with matching ad-hoc identity ("-").
"${developer_directory}/usr/bin/xcodebuild" \
    -project "${project_path}" \
    -scheme ReMarkableMirror \
    -configuration Debug \
    -destination 'platform=macOS' \
    -derivedDataPath "${derived_data_path}" \
    ARCHS=arm64 \
    ONLY_ACTIVE_ARCH=YES \
    CODE_SIGN_IDENTITY=- \
    CODE_SIGN_STYLE=Manual \
    DEVELOPMENT_TEAM="" \
    test
