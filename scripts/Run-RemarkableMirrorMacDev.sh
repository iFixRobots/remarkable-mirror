#!/bin/zsh

set -euo pipefail

script_directory=${0:A:h}
repository_root=${script_directory:h}
derived_data_path=${DERIVED_DATA_PATH:-${repository_root}/tmp/mirror/dev-derived}
dev_home=${RMMIRROR_DEV_HOME:-${repository_root}/tmp/mirror/dev-home}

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

if [[ "${RMMIRROR_SKIP_BUILD:-0}" != "1" ]]; then
    "${script_directory}/Build-RemarkableMirrorMac.sh"
fi

app_executable="${derived_data_path}/Build/Products/Debug/reMarkable Mirror.app/Contents/MacOS/reMarkable Mirror"
if [[ ! -x "${app_executable}" ]]; then
    print -u2 "Missing Debug app executable at ${app_executable}."
    exit 1
fi

mkdir -p "${dev_home}"
export RMMIRROR_DEV_HOME=${dev_home}
exec "${app_executable}" "$@"
