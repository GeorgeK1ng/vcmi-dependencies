#!/usr/bin/env bash
set -euo pipefail
set -x

# helpers

tempDir="${RUNNER_TEMP:-${TMPDIR:-${TEMP:-${TMP:-/tmp}}}}"
tempDir="${tempDir//\\//}" # for Windows

scriptDir=$(cd "$(dirname "$0")" && pwd)
cciRecipePathQt='recipes/qt'
cciRepoName='conan-center-index'
# Pin the recipe whose conandata and source checksum the Qt patch was verified against.
cciQtRecipeRevision='990ef02afd83fa965fa654bdf3c156609f89f8b8'
conanOptionOrdinaryLuaLib='&:lua_lib=lua'
conanOptionTargetPreWindows10='&:target_pre_windows10=True'
conanOptionQtVersionPrefix='&:qt_version='
if command -v python3 >/dev/null ; then
	python=python3
else
	python=python
fi

colored_echo() {
	reset='\033[0m'
	printf "\\033[0;${1}m%s${reset}\n" "$2"
}

error() {
	red=31
	colored_echo $red "$1"
	exit 1
}

print_current_step() {
	green=32
	[ "${BUILD_ACTION:-}" ] || colored_echo $green "executing step: ${FUNCNAME[1]}"
}

# performs `pushd` inside the cloned repo
clone_repo() {
	local repoUrl="$1"
	local repoPath="$tempDir/$2"
	local branch="$3"
	local sparseCheckoutPaths=("${@:4}")
	local hasSparseCheckout=""

	[ ${#sparseCheckoutPaths[@]} -eq 0 ] || hasSparseCheckout=1

	git clone \
		--branch "$branch" \
		--depth 1 \
		--no-tags \
		--single-branch \
		${hasSparseCheckout:+ --no-checkout --sparse} \
		"$repoUrl.git" "$repoPath"
	pushd "$repoPath"

	if [ "${hasSparseCheckout:-}" ] ; then
		git sparse-checkout set "${sparseCheckoutPaths[@]}"
		git checkout
	fi
}

delete_current_dir_and_popd() {
	clonedRepo=$(pwd)
	popd
	rm -rf "$clonedRepo"
}

build_recipes() {
	for p in "$@" ; do
		IFS_OLD="$IFS"
		IFS=/
		read -r package version <<<"$p"
		IFS="$IFS_OLD"

		if [[ "${PACKAGE_PATH:-}" ]] ; then
			packagePath="$PACKAGE_PATH"
		elif [[ $package == qt ]] ; then
			if [[ $version == 6.* ]] ; then
				packagePath="$cciRecipePathQt/6.x.x"
			else
				packagePath="$cciRecipePathQt/5.x.x"
			fi
		else
			packagePath="recipes/$package/all"
		fi

		conan create "$packagePath" \
			--version="$version" \
			"${CONAN_PROFILES_ARRAY[@]}" \
			--build=missing \
			--test-folder= \
			--core-conf core.sources.patch:extra_path="${CONAN_PATCH_EXTRA_PATH:-$scriptDir/conan_patches}" \
			--options "qt/*:android_sdk=${ANDROID_HOME:-}"
	done
}

verify_patched_qt_recipe() {
	local qtVersion="$1"
	local qtRef="qt/$qtVersion"
	local recipePath
	local exportSourcesPath
	recipePath=$(conan cache path "$qtRef")
	exportSourcesPath=$(conan cache path "$qtRef" --folder=export_source)

	grep -Fq "patches/$qtVersion-win7.diff" "$recipePath/conandata.yml" \
		|| error "$qtRef cache recipe does not contain the Windows 7 patch metadata"
	test -f "$exportSourcesPath/patches/$qtVersion-win7.diff" \
		|| error "$qtRef cache recipe does not contain the exported Windows 7 patch"
	if [[ $qtVersion == '6.8.3' ]] ; then
		grep -Fq 'patches/6.8.3-win7-d3d11.diff' "$recipePath/conandata.yml" \
			|| error "$qtRef cache recipe does not contain the D3D11 fallback patch metadata"
		grep -Fq 'patches/6.8.3-win7-sdk.diff' "$recipePath/conandata.yml" \
			|| error "$qtRef cache recipe does not contain the Win7 SDK fix patch metadata"
		test -f "$exportSourcesPath/patches/6.8.3-win7-d3d11.diff" \
			|| error "$qtRef cache recipe does not contain the exported D3D11 fallback patch"
		test -f "$exportSourcesPath/patches/6.8.3-win7-sdk.diff" \
			|| error "$qtRef cache recipe does not contain the exported Win7 SDK fix patch"
	elif [[ $qtVersion == '6.11.1' ]] ; then
		grep -Fq 'patches/6.11.1-win7-build.diff' "$recipePath/conandata.yml" \
			|| error "$qtRef cache recipe does not contain the Win7 build patch metadata"
		test -f "$exportSourcesPath/patches/6.11.1-win7-build.diff" \
			|| error "$qtRef cache recipe does not contain the exported Win7 build patch"
	fi
	conan list "$qtRef:*" | grep -Fq "$qtRef" \
		|| error "$qtRef patched package was not created"
}

# build steps

# required: CONAN_PROFILES_JSON_ARRAY env var
prepare() {
	print_current_step
	if [ -z "${CONAN_PROFILES_JSON_ARRAY:-}" ] ; then
		error "CONAN_PROFILES_JSON_ARRAY env var not set"
	fi

	digitRE='[[:digit:]]'
	cmake="cmake/$(cmake --version | grep -E --max-count=1 --only-matching "$digitRE+\\.$digitRE+\\.$digitRE+")"
	ninja="ninja/$(ninja --version)"

	buildContextSettings=""
	if [[ "${QT_VARIANT:-qt5}" == qt6-* ]] ; then
		# qttools makes Qt a native build requirement. Conan's auto-detected
		# build profile defaults to C++14, while Qt 6 requires at least C++17.
		# Keep this override exclusive to legacy Windows builds; every other
		# platform retains its existing auto-detected build-profile standard.
		buildContextSettings="
[settings]
compiler.cppstd=17"
	fi

	platformTools="$buildContextSettings
[platform_tool_requires]
$cmake
$ninja

[replace_tool_requires]
cmake/*: $cmake
ninja/*: $ninja

[conf]
tools.cmake.cmaketoolchain:generator=Ninja"

	platformToolsProfile="$tempDir/platformTools"
	echo "$platformTools" > "$platformToolsProfile"

	# builds a list of profile parameters
	profiles=$($python -c '
import json, sys
profilePaths = [f"--profile=\"{sys.argv[1]}/{profile}\"" for profile in json.loads(sys.argv[2])]
print(" ".join(profilePaths))
	' "$scriptDir/conan_profiles" "$CONAN_PROFILES_JSON_ARRAY")

	eval CONAN_PROFILES_ARRAY="($profiles --profile='$platformToolsProfile' \
		--profile:build=default --profile:build='$platformToolsProfile')"

	# CI captures output to place the variable in GitHub env
	echo CONAN_PROFILES="${CONAN_PROFILES_ARRAY[*]}"
}

install_system_libs() {
	print_current_step
	if [ -z "${CONAN_SYSTEM_LIBS:-}" ] ; then
		echo 'no system libs defined, skip'
		return
	fi

	clone_repo 'https://github.com/kambala-decapitator/conan-system-libs' conan-system-libs main

	for p in $CONAN_SYSTEM_LIBS ; do
		conan create "$p" --user system
	done

	delete_current_dir_and_popd
}

build_recipes_with_patches() {
	print_current_step
	clone_repo "https://github.com/conan-io/$cciRepoName" "$cciRepoName" master \
		recipes/minizip \
		recipes/onnx \
		recipes/onnxruntime \
		$cciRecipePathQt \

	# versions must be synced with: conan_patches/<package>/conandata.yml
	# if no custom patches are required for a package, it should be removed from here
	build_recipes minizip/1.3.2

	if [[ "${QT_VARIANT:-qt5}" == qt6-* ]] ; then
		case "$QT_VARIANT" in
			qt6-8-3) qtVersion='6.8.3' ;;
			qt6-11-1) qtVersion='6.11.1' ;;
			*) error "unknown Qt variant: $QT_VARIANT" ;;
		esac
		# Use the same pinned recipe for every Windows Qt 6 package. Win7 source
		# and recipe patches remain exclusive to the x86/x64 legacy builds;
		# native Windows ARM64 targets Windows 10 and uses upstream Qt unchanged.
		git fetch --no-tags origin "$cciQtRecipeRevision"
		git -c advice.detachedHead=false checkout FETCH_HEAD
		# Align Brotli with FreeType and keep md4c compatible with Qt's Markdown importer.
		git apply "$scriptDir/conan_patches/qt6/dependency-ranges.diff"
		if [[ "${platform:-}" == 'windows-arm64' ]] ; then
			qtUpstreamPatchPath="$tempDir/qt-upstream-patches"
			mkdir -p "$qtUpstreamPatchPath"
			CONAN_PATCH_EXTRA_PATH="$qtUpstreamPatchPath" build_recipes "qt/$qtVersion"
			conan list "qt/$qtVersion:*" | grep -Fq "qt/$qtVersion" \
				|| error "qt/$qtVersion package was not created"
		else
			git apply --check "$scriptDir/conan_patches/qt6/recipe.diff"
			git apply "$scriptDir/conan_patches/qt6/recipe.diff"
			build_recipes "qt/$qtVersion"
			verify_patched_qt_recipe "$qtVersion"

			# The same sparse CCI checkout is reused by the following ONNX step.
			# Restore only the tracked recipe edit before switching commits.
			git apply --reverse --check "$scriptDir/conan_patches/qt6/recipe.diff"
			git apply --reverse "$scriptDir/conan_patches/qt6/recipe.diff"
		fi
		git apply --reverse "$scriptDir/conan_patches/qt6/dependency-ranges.diff"
	fi

	# not deleting the cloned repo because it's still used in the next step
	popd
}

build_onnx_recipes_with_patches() {
	print_current_step
	pushd "$tempDir/$cciRepoName"

	# parent of d6cf51e85d5c869bc794a6f68efc5a55834c806e where ONNX* recipes changed
	git fetch --no-tags origin 2d65e6a1500a8be291ddd16ef6360b6edbafd803
	git -c advice.detachedHead=false checkout FETCH_HEAD

	# Patch conan recipe to support msvc version 192
	git apply --ignore-whitespace "$scriptDir/conan_patches/onnxruntime/recipe.diff"

	# order matters! onnxruntime depends on onnx
	build_recipes \
		onnx/1.16.2 \
		onnxruntime/1.18.1 \

	delete_current_dir_and_popd
}

build_recipes_from_cci_pull_requests() {
	print_current_step
	if [[ "${QT_VARIANT:-qt5}" != 'qt5' ]] ; then
		echo "patched ${QT_VARIANT} already built; skip the unrelated Qt 5 recipe"
		return
	fi
    # TODO: remove Qt5 when the following are merged:
	# - https://github.com/conan-io/conan-center-index/pull/28251
	# - https://github.com/conan-io/conan-center-index/pull/29299

	clone_repo "https://github.com/kambala-decapitator/$cciRepoName" cci-fork vcmi \
		$cciRecipePathQt \

	build_recipes \
		qt/5.15.19 \

	delete_current_dir_and_popd
}

build_custom_recipes() {
	print_current_step

	if [[ "${CONAN_OPTIONS:-}" != *"$conanOptionOrdinaryLuaLib"* ]] ; then
		clone_repo "https://github.com/kambala-decapitator/conan-luajit" luajit master
		PACKAGE_PATH=. build_recipes "luajit/$(<"$scriptDir/luajit_version")"
		delete_current_dir_and_popd
	fi
}

build_normal_recipes() {
	print_current_step
	conan install "$scriptDir" \
		--output-folder=conan-generated \
		--build=missing \
		"${CONAN_PROFILES_ARRAY[@]}" \
		${CONAN_OPTIONS_ARRAY:+ "${CONAN_OPTIONS_ARRAY[@]}"}
}

# only for CI
remove_build_requirements_binaries() {
	graphFile="$tempDir/graph.json"
	packageListFile="$tempDir/pkglist.json"

	conan graph info "$scriptDir" \
		"${CONAN_PROFILES_ARRAY[@]}" \
		${CONAN_OPTIONS_ARRAY:+ "${CONAN_OPTIONS_ARRAY[@]}"} \
		--format=json \
		--build=never \
		--no-remote \
		> "$graphFile"
	conan list \
		--graph "$graphFile" \
		--graph-context=build-only \
		--format=json \
		> "$packageListFile"
	conan remove --list "$packageListFile" --confirm

	rm -f "$graphFile" "$packageListFile"
}


# actual script

platform="${1:-${BUILD_PLATFORM:-}}"
case "$platform" in
	android-32|android-armv7|android-armeabi-v7a)
		CONAN_PROFILES_JSON_ARRAY='["android-32-ndk", "base/android-system"]'
		CONAN_SYSTEM_LIBS='zlib'
		;;
	android-64|android-arm64|android-arm64-v8a)
		CONAN_PROFILES_JSON_ARRAY='["android-64-ndk", "base/android-system"]'
		CONAN_SYSTEM_LIBS='zlib'
		;;
	android-x64)
		CONAN_PROFILES_JSON_ARRAY='["android-x64-ndk", "base/android-system"]'
		CONAN_SYSTEM_LIBS='zlib'
		;;
	ios|ios-arm64)
		CONAN_PROFILES_JSON_ARRAY='["ios-arm64", "base/apple-system"]'
		CONAN_SYSTEM_LIBS='bzip2 libiconv sqlite3 zlib'
		;;
	linux-arm64)
		CONAN_PROFILES_JSON_ARRAY='["linux-arm64"]'
		;;
	linux-x64)
		CONAN_PROFILES_JSON_ARRAY='["linux-x64"]'
		;;
	mac-arm|macos-arm64)
		CONAN_PROFILES_JSON_ARRAY='["macos-arm", "base/apple-system"]'
		CONAN_SYSTEM_LIBS='bzip2 libiconv sqlite3 zlib'
		;;
	mac-intel|macos-intel)
		CONAN_PROFILES_JSON_ARRAY='["macos-intel", "base/apple-system"]'
		CONAN_SYSTEM_LIBS='bzip2 libiconv sqlite3 zlib'
		;;
	windows-arm64)
		CONAN_PROFILES_JSON_ARRAY='["msvc-arm64"]'
		case "${QT_VARIANT:-qt5}" in
			qt5) qtVersion='qt5' ;;
			qt6-8-3) qtVersion='6.8.3' ;;
			qt6-11-1) qtVersion='6.11.1' ;;
			*) error "unknown Qt variant: ${QT_VARIANT:-}" ;;
		esac
		# Windows on ARM starts with Windows 10, so select only the Qt version;
		# the legacy target_pre_windows10 definitions remain exclusive to x86/x64.
		CONAN_OPTIONS="--options '${conanOptionQtVersionPrefix}${qtVersion}'"
		;;
	windows-x64)
		CONAN_PROFILES_JSON_ARRAY='["msvc-x64"]'
		case "${QT_VARIANT:-qt5}" in
			qt5) qtVersion='qt5' ;;
			qt6-8-3) qtVersion='6.8.3' ;;
			qt6-11-1) qtVersion='6.11.1' ;;
			*) error "unknown Qt variant: ${QT_VARIANT:-}" ;;
		esac
		CONAN_OPTIONS="--options '$conanOptionTargetPreWindows10' --options '${conanOptionQtVersionPrefix}${qtVersion}'"
		;;
	windows-x86)
		CONAN_PROFILES_JSON_ARRAY='["msvc-x86"]'
		case "${QT_VARIANT:-qt5}" in
			qt5) qtVersion='qt5' ;;
			qt6-8-3) qtVersion='6.8.3' ;;
			qt6-11-1) qtVersion='6.11.1' ;;
			*) error "unknown Qt variant: ${QT_VARIANT:-}" ;;
		esac
		CONAN_OPTIONS="--options '$conanOptionTargetPreWindows10' --options '${conanOptionQtVersionPrefix}${qtVersion}'"
		;;
	*)
		[ -z "$platform" ] || error "unknown platform: $platform"
		;;
esac
eval CONAN_OPTIONS_ARRAY="(${CONAN_OPTIONS:-})"

if $python -c 'import platform; exit(0 if platform.system() == "Windows" else 1)' ; then
	# WINDOWS_PERL_DIR is a workaround for https://bugreports.qt.io/browse/QTBUG-84543
	[ "${WINDOWS_PERL_DIR:-}" ] || error "WINDOWS_PERL_DIR env var not set"
	export PATH="$WINDOWS_PERL_DIR:$PATH"
fi

if [ "${BUILD_ACTION:-}" ] ; then
	# CI stores string variable, but we need an actual array
	[ -z "${CONAN_PROFILES:-}" ] || eval CONAN_PROFILES_ARRAY="($CONAN_PROFILES)"
	"$BUILD_ACTION"
	exit 0
fi

# execute all steps
prepare
install_system_libs
build_recipes_with_patches
build_onnx_recipes_with_patches # TODO: remove after fixing build against new recipes
build_recipes_from_cci_pull_requests
build_custom_recipes
build_normal_recipes
