#!/usr/bin/env bash

CWD=$(pwd)
TEMP_DIR="temp"
BIN_DIR="bin"
BUILD_DIR="build"
DL_SRCS=("direct" "archive" "apkmirror")

# Signing keys. Files are gitignored; CI writes them from repository secrets,
# local builds can drop them in the repo root or point the vars elsewhere.
KS_ENV_FILE=${KS_ENV_FILE:-.env.keys}
# shellcheck source=/dev/null
if [ -f "$KS_ENV_FILE" ]; then . "$KS_ENV_FILE"; fi
KS_FILE=${KS_FILE:-ks.keystore}
KS_P12_FILE=${KS_P12_FILE:-ks-p12.keystore}
KS_ALIAS=${KS_ALIAS:-jhc}
KS_STORE_PASS=${KS_STORE_PASS:-}
KS_KEY_PASS=${KS_KEY_PASS:-$KS_STORE_PASS}

require_signing_keys() {
	if [ -z "$KS_STORE_PASS" ] || [ ! -f "$KS_FILE" ] || [ ! -f "$KS_P12_FILE" ]; then
		abort "signing keys are not configured.
	Need '$KS_FILE', '$KS_P12_FILE' and KS_STORE_PASS.
	Local builds: put them in .env.keys (sourced automatically, see below).
	CI: set the KEYSTORE_P12_B64 / KEYSTORE_BKS_B64 / KEYSTORE_PASS / KEYSTORE_ALIAS secrets."
	fi
}

if [ "${GITHUB_TOKEN-}" ]; then GH_HEADER="Authorization: token ${GITHUB_TOKEN}"; else GH_HEADER=; fi
NEXT_VER_CODE=${NEXT_VER_CODE:-$(date +'%Y%m%d')}

toml_prep() {
	if [ ! -f "$1" ]; then return 1; fi
	if [ "${1##*.}" == toml ]; then
		__TOML__=$($TOML --output json --file "$1" .)
	elif [ "${1##*.}" == json ]; then
		__TOML__=$(cat "$1")
	else abort "config extension not supported"; fi
}
toml_get_table_names() { jq -r -e 'to_entries[] | select(.value | type == "object") | .key' <<<"$__TOML__"; }
toml_get_table_main() { jq -r -e 'to_entries | map(select(.value | type != "object")) | from_entries' <<<"$__TOML__"; }
toml_get_table() { jq -r -e ".\"${1}\"" <<<"$__TOML__"; }
toml_get() {
	local op quote_placeholder=$'\001'
	op=$(jq -r ".\"${2}\" | values" <<<"$1")
	if [ "$op" ]; then
		op="${op#"${op%%[![:space:]]*}"}"
		op="${op%"${op##*[![:space:]]}"}"
		op=${op//\\\'/$quote_placeholder}
		op=${op//"''"/$quote_placeholder}
		op=${op//"'"/'"'}
		op=${op//$quote_placeholder/$'\''}
		echo "$op"
	else return 1; fi
}

pr() { echo -e "\033[0;32m[+] ${1}\033[0m"; }
epr() {
	echo >&2 -e "\033[0;31m[-] ${1}\033[0m"
	if [ "${GITHUB_REPOSITORY-}" ]; then echo >&2 -e "::error::utils.sh [-] ${1}\n"; fi
}
wpr() {
	echo >&2 -e "\033[0;33m[!] ${1}\033[0m"
	if [ "${GITHUB_REPOSITORY-}" ]; then echo >&2 -e "::warning::utils.sh [!] ${1}\n"; fi
}

_clean_tmp() {
	rm -rf ./${TEMP_DIR}/*tmp.* ./${TEMP_DIR}/*tmp_* ./${TEMP_DIR}/*/*tmp.* ./${TEMP_DIR}/*-temporary-files ./*-temporary-files
}

abort() {
	epr "ABORT: ${1-}"
	_clean_tmp
	trap - SIGTERM SIGINT EXIT
	kill -9 -- -$$ 2>/dev/null
	exit 1
}
java() {
	if [ "${JAVA_HOME_21_X64-}" ]; then
		env -i JAVA_HOME="$JAVA_HOME_21_X64" "$JAVA_HOME_21_X64"/bin/java --enable-native-access=ALL-UNNAMED "$@"
	else
		env -i java --enable-native-access=ALL-UNNAMED "$@"
	fi
}

# The pre-patched app checks live in the shared extension as a /Check class
# with a boolean shouldRun() (patches 2.6.0: app/morphe/extension/shared/checks/Check).
# paccer.jar rewrites shouldRun() to return false and exits 1 with no output
# when it finds no such method, so check for it first: patches 2.7.0 removed
# the checks package, and that bundle must build without a strip, not fail.
mph_checks_present() {
	unzip -p "$1" "$2" 2>/dev/null | grep -a -E 'shouldRun|/Check;' >/dev/null
}

get_prebuilts() {
	local cli_src=$1 cli_ver=$2 patches_src=$3 patches_ver=$4
	pr "Getting prebuilts (${patches_src%/*})" >&2
	local cl_dir=${patches_src%/*}
	cl_dir=${TEMP_DIR}/${cl_dir,,}-rv
	[ -d "$cl_dir" ] || mkdir "$cl_dir"

	for src_ver in "Patches $patches_src $patches_ver" "CLI $cli_src $cli_ver"; do
		set -- $src_ver
		local tag=$1 src=$2 ver=${3-}

		local dir=${src%/*}
		dir=${TEMP_DIR}/${dir,,}-rv
		[ -d "$dir" ] || mkdir "$dir"

		local rel_url="https://api.github.com/repos/${src}/releases" name_ver
		if [ "$ver" = "dev" ]; then
			local resp
			resp=$(gh_req "$rel_url" -) || return 1
			ver=$(jq -e -r '.[] | .tag_name' <<<"$resp" | get_highest_ver) || return 1
		fi
		if [ "$ver" = "latest" ]; then
			rel_url+="/latest"
			name_ver="*"
		else
			rel_url+="/tags/${ver}"
			name_ver="$ver"
		fi

		local file
		if [ "$tag" = "CLI" ]; then
			file=$(find "$dir" -maxdepth 1 -name "*cli-${name_ver#v}*.jar" -o -name "*desktop-${name_ver#v}*.jar" -type f 2>/dev/null)
			local grab_cl="false"
		elif [ "$tag" = "Patches" ]; then
			file=$(find "$dir" -maxdepth 1 -name "*patches-${name_ver#v}.*" -type f 2>/dev/null)
			local grab_cl="true"
		else abort unreachable; fi

		local url tag_name matches
		if [ "$ver" = "latest" ]; then
			file=$(grep -v '/[^/]*dev[^/]*$' <<<"$file" | head -1)
		else
			file=$(grep "/[^/]*${ver#v}[^/]*\$" <<<"$file" | head -1)
		fi
		if [ -z "$file" ]; then
			local resp asset name
			resp=$(gh_req "$rel_url" -) || return 1
			tag_name=$(jq -r '.tag_name' <<<"$resp") || return 1
			matches=$(jq -e '.assets | map(select(.name | (endswith("asc") or endswith("json")) | not))' <<<"$resp") || return 1
			if [ "$(jq 'length' <<<"$matches")" -gt 1 ]; then
				local matches_new
				matches_new=$(jq -e -r 'map(select(.name | contains("-dev") | not))' <<<"$matches")
				if [ "$(jq 'length' <<<"$matches_new")" -eq 1 ]; then
					matches=$matches_new
				fi
			fi
			if [ "$(jq 'length' <<<"$matches")" -eq 0 ]; then
				epr "No asset was found"
				return 1
			elif [ "$(jq 'length' <<<"$matches")" -ne 1 ]; then
				wpr "More than 1 asset was found for this release. Falling back to the first one found..."
			fi
			asset=$(jq -r ".[0]" <<<"$matches")
			url=$(jq -r .url <<<"$asset")
			name=$(jq -r .name <<<"$asset")
			if [ "$tag" = "Patches" ]; then
				local name_ext="${name##*.}"
				name="patches-${tag_name#v}.${name_ext}"
			fi

			file="${dir}/${name}"
			gh_dl "$file" "$url" >&2 || return 1
			echo "$tag: ${src}/${name}  " >>"${cl_dir}/changelog.md"
		else
			local grab_cl="false"
			name=$(basename "$file")
			tag_name=$(cut -d'-' -f2- <<<"$name")
			tag_name=v${tag_name%.*}
		fi

		if [ "$tag" = "Patches" ]; then
			if [ "$grab_cl" = "true" ]; then echo -e "[Changelog](https://github.com/${src}/releases/tag/${tag_name})\n" >>"${cl_dir}/changelog.md"; fi
			if [ "$REMOVE_MPH_INTEGRATIONS_CHECKS" = "true" ]; then
				local extensions_ext shared_ext
				extensions_ext=$(unzip -l "${file}" "extensions/shared.*" | grep -o "shared\..*") || :
				extensions_ext="${extensions_ext#*.}"
				if [ -z "$extensions_ext" ]; then
					epr "No shared extension found in '$file'"
					return 1
				fi
				shared_ext="extensions/shared.${extensions_ext}"
				if ! mph_checks_present "$file" "$shared_ext"; then
					pr "No integration checks in '$file'; skipping the strip" >&2
				else
					(
						mkdir -p "${file}-zip" || return 1
						unzip -qo "${file}" -d "${file}-zip" || return 1
						java -cp "${BIN_DIR}/paccer.jar:${BIN_DIR}/dexlib2.jar" com.jhc.Main "${file}-zip/${shared_ext}" "${file}-zip/extensions/shared-patched.${extensions_ext}" || return 1
						mv -f "${file}-zip/extensions/shared-patched.${extensions_ext}" "${file}-zip/${shared_ext}" || return 1
						rm "${file}" || return 1
						cd "${file}-zip" || abort
						zip -0rq "${CWD}/${file}" . || return 1
					) >&2 || {
						rm -r "${file}-zip" || :
						epr "Failed to strip integration checks from '$file' (needs unzip, zip and java on PATH)"
						return 1
					}
					rm -r "${file}-zip" || :
				fi
			fi
		fi
		echo -n "$file "
	done
	echo
}

set_prebuilts() {
	APKSIGNER="${BIN_DIR}/apksigner.jar"
	local arch
	arch=$(uname -m)
	if [ "$arch" = aarch64 ]; then arch=arm64; elif [ "${arch:0:5}" = "armv7" ]; then arch=arm; fi
	HTMLQ="${BIN_DIR}/htmlq/htmlq-${arch}"
	TOML="${BIN_DIR}/toml/tq-${arch}"
}

config_update() {
	if [ ! -f build.md ]; then abort "build.md not available"; fi
	declare -A sources
	: >"$TEMP_DIR"/skipped
	local upped=()
	local prcfg=false
	for table_name in $(toml_get_table_names); do
		if [ -z "$table_name" ]; then continue; fi
		t=$(toml_get_table "$table_name")
		enabled=$(toml_get "$t" enabled) || enabled=true
		if [ "$enabled" = "false" ]; then continue; fi
		PATCHES_SRC=$(toml_get "$t" patches-source) || PATCHES_SRC=$DEF_PATCHES_SRC
		PATCHES_VER=$(toml_get "$t" patches-version) || PATCHES_VER=$DEF_PATCHES_VER
		if [[ -v sources["$PATCHES_SRC/$PATCHES_VER"] ]]; then
			if [ "${sources["$PATCHES_SRC/$PATCHES_VER"]}" = 1 ]; then upped+=("$table_name"); fi
		else
			sources["$PATCHES_SRC/$PATCHES_VER"]=0
			local rel_url="https://api.github.com/repos/${PATCHES_SRC}/releases"
			if [ "$PATCHES_VER" = "dev" ]; then
				last_patches=$(gh_req "$rel_url" - | jq -e -r '.[0]') || continue
			elif [ "$PATCHES_VER" = "latest" ]; then
				last_patches=$(gh_req "$rel_url/latest" -) || continue
			else
				last_patches=$(gh_req "$rel_url/tags/${PATCHES_VER}" -) || continue
			fi
			tag_name=$(jq -e -r '.tag_name' <<<"$last_patches") || abort "config_update error: No tag name"
			if ! last_patches=$(jq -e -r '.assets[] | select(.name | (endswith("asc") or endswith("json")) | not) | .name' <<<"$last_patches"); then
				abort "config_update error: '$last_patches'"
			fi
			if [ "$last_patches" ]; then
				local name_ext="${last_patches##*.}"
				last_patches="patches-${tag_name#v}.${name_ext}"

				if ! OP=$(grep -m1 "^Patches: ${PATCHES_SRC}/${last_patches}" build.md); then
					sources["$PATCHES_SRC/$PATCHES_VER"]=1
					prcfg=true
					upped+=("$table_name")
				elif [ -f failed_prev ] && grep -qE "^${table_name//./\\.}( |$)" failed_prev; then
					# patches unchanged, but this app failed in the last run: retry
					# it on its own instead of waiting for the next release. Do not
					# flag the whole patches source.
					prcfg=true
					upped+=("$table_name")
				else
					echo "$OP" >>"$TEMP_DIR"/skipped
				fi
			fi
		fi
	done
	if [ "$prcfg" = true ]; then
		local query=""
		for table in "${upped[@]}"; do
			if [ -n "$query" ]; then query+=" or "; fi
			query+=".key == \"$table\""
		done
		jq "to_entries | map(select(${query} or (.value | type != \"object\"))) | from_entries" <<<"$__TOML__"
	fi
}

_req() {
	local ip="$1" op="$2"
	shift 2
	local dlp="$op"
	if [ "$op" != - ]; then
		if [ -f "$op" ]; then return; fi
		dlp="$(dirname "$op")/tmp.$(basename "$op")"
		if [ -f "$dlp" ]; then
			while [ -f "$dlp" ]; do sleep 1; done
			return
		fi
	fi
	if ! curl -L -c "$TEMP_DIR/cookie.txt" -b "$TEMP_DIR/cookie.txt" --connect-timeout 10 --max-time 1800 \
		--retry 3 --retry-delay 2 --retry-connrefused --fail -s -S "$@" "$ip" -o "$dlp"; then
		epr "Request failed: $ip"
		if [ "$dlp" != - ]; then rm -f "$dlp"; fi
		return 1
	fi
	if [ "$dlp" != - ]; then
		mv -f "$dlp" "$op"
	fi
}
req() { _req "$1" "$2" -H "User-Agent: Mozilla/5.0 (X11; Linux x86_64; rv:108.0) Gecko/20100101 Firefox/108.0"; }
gh_req() { _req "$1" "$2" -H "$GH_HEADER"; }
gh_dl() {
	if [ ! -f "$1" ]; then
		pr "Getting '$1' from '$2'"
		_req "$2" "$1" -H "$GH_HEADER" -H "Accept: application/octet-stream"
	fi
}

log() { echo -e "$1  " >>"build.md"; }
get_highest_ver() {
	local vers m
	vers=$(tee)
	m=$(head -1 <<<"$vers")
	if ! semver_validate "$m"; then echo "$m"; else sort -s -t- -k1,1Vr <<<"$vers" | head -1; fi
}
semver_validate() {
	local a="${1%-*}"
	local a="${a#v}"
	local ac="${a//[.0-9]/}"
	[ ${#ac} = 0 ]
}
get_patch_last_supported_ver() {
	local list_patches=$1 pkg_name=$2 inc_sel=$3 is_experimental=$4
	# _exc_sel=$4 _exclusive=$5
	local op
	if [ "$inc_sel" ]; then
		if ! op=$(awk '{$1=$1}1' <<<"$list_patches"); then
			epr "list-patches: '$op'"
			return 1
		fi
		local ver vers="" NL=$'\n'
		while IFS= read -r line; do
			line="${line:1:${#line}-2}"
			ver=$(sed -n "/^Name: $line\$/,/^\$/p" <<<"$op" | sed -n "/^Compatible versions:\$/,/^\$/p" | tail -n +2)
			vers=${ver}${NL}
		done <<<"$(list_args "$inc_sel")"
		vers=$(awk '{$1=$1}1' <<<"$vers")
		if [ "$vers" ]; then
			get_highest_ver <<<"$vers"
			return
		fi
	fi
	op=$(patches_list_versions "$cli_jar" "$patches_jar" "$pkg_name" "$is_experimental") || return 1
	op=$(sed -n '/Most common compatible versions:/,$p' <<<"$op" | awk 'NR > 1 {print $1}')
	if [ -z "$op" ]; then
		abort "No patches found for '$pkg_name' in patches '$patches_jar'"
	elif [ "$op" = "Any" ]; then
		return
	fi
	get_highest_ver <<<"$op" || return 1
}

patches_list_versions() {
	local cli_jar=$1 patches_jar=$2 pkg_name=$3 is_experimental=$4
	local op

	local -a cmd=(java -jar "$cli_jar" list-versions --patches="$patches_jar" -f "$pkg_name")
	[ "$is_experimental" = "true" ] && cmd+=("-x")
	if op=$("${cmd[@]}" 2>&1); then
		echo "$op"
		return
	fi

	# older CLIs take the patches file positionally
	cmd=(java -jar "$cli_jar" list-versions "$patches_jar" -f "$pkg_name")
	[ "$is_experimental" = "true" ] && cmd+=("-x")
	if op=$("${cmd[@]}" 2>&1); then
		echo "$op"
		return
	fi

	epr "Could not list versions ($pkg_name) $cli_jar: '$op'"
	return 1
}
patches_list() {
	local cli_jar=$1 patches_jar=$2 pkg_name=$3 is_experimental=$4
	local op
	local -a cmd=(java -jar "$cli_jar" list-patches -p "$patches_jar" --filter-package-name "$pkg_name" --versions --packages -b)
	[ "$is_experimental" = "true" ] && cmd+=("-x")
	if ! op=$("${cmd[@]}" 2>&1); then
		cmd=(java -jar "$cli_jar" list-patches --patches "$patches_jar" -f "$pkg_name" --with-versions --with-packages)
		[ "$is_experimental" = "true" ] && cmd+=("-x")
		if ! op=$("${cmd[@]}" 2>&1); then
			epr "Could not get patches list ($pkg_name) $cli_jar: '$op'"
			return 1
		fi

	fi
	echo "$op"
}

isoneof() {
	local i=$1 v
	shift
	for v; do [ "$v" = "$i" ] && return 0; done
	return 1
}

sign_apk() {
	local input=$1 output=$2
	require_signing_keys
	local op
	if ! op=$(java -jar "$APKSIGNER" sign --ks "$KS_P12_FILE" --ks-pass pass:"$KS_STORE_PASS" \
		--key-pass pass:"$KS_KEY_PASS" --ks-key-alias "$KS_ALIAS" \
		--v1-signing-enabled false --v2-signing-enabled true --v3-signing-enabled true \
		--out "$output" "$input" 2>&1); then
		epr "apksigner error: $op"
		return 1
	fi
	rm -f "${output}.idsig" 2>/dev/null || :
	return 0
}

merge_splits() {
	local bundle=$1 output=$2
	pr "Merging splits"
	if [ ! -f "$TEMP_DIR/apkeditor.jar" ]; then
		local resp dlurl
		resp=$(gh_req "https://api.github.com/repos/REAndroid/APKEditor/releases/latest" -) || return 1
		dlurl=$(jq -e -r '.assets[] | select(.name | endswith(".jar")) | .browser_download_url' <<<"$resp") || return 1
		gh_dl "$TEMP_DIR/apkeditor.jar" "$dlurl" >/dev/null || return 1
	fi
	if ! OP=$(java -jar "$TEMP_DIR/apkeditor.jar" merge -i "$bundle" -o "${output}-unsigned" -clean-meta -f 2>&1); then
		epr "APKEditor error: $OP"
		return 1
	fi
	# sign the merged stock apk
	require_signing_keys
	if ! sign_apk "${output}-unsigned" "${output}"; then
		epr "apksigner error: could not sign merged apk"
		return 1
	fi
	rm -f "${output}-unsigned" 2>/dev/null || :
	return 0
}

# -------------------- apkmirror --------------------
apkmirror_search() {
	local resp="$1" dpi="$2" arch="$3" apk_bundle="$4"
	local dlurl="" node app_table emptyCheck

	local apparch=('universal' 'noarch' 'arm64-v8a + armeabi-v7a')
	if [ "$arch" != "all" ]; then
		apparch+=("$arch")
	fi

	local appdpi=("nodpi" "anydpi")
	if [ "$dpi" ]; then
		# intentional splitting: $dpi is a space-separated list of dpi variants
		# shellcheck disable=SC2206
		appdpi+=($dpi)
	fi

	for ((n = 1; n < 40; n++)); do
		node=$($HTMLQ "div.table-row.headerFont:nth-last-child($n)" -r "span:nth-child(n+3)" <<<"$resp")
		if [ -z "$node" ]; then break; fi
		emptyCheck=$($HTMLQ -t -w "div.table-cell:nth-child(1) > a:nth-child(1)" <<<"$node" | xargs)
		if [ -z "$emptyCheck" ]; then break; fi
		app_table=$($HTMLQ --text --ignore-whitespace <<<"$node")
		if [ "$(sed -n 3p <<<"$app_table")" != "$apk_bundle" ]; then continue; fi
		dlurl=$($HTMLQ --base https://www.apkmirror.com --attribute href "div:nth-child(1) > a:nth-child(1)" <<<"$node")
		if isoneof "$(sed -n 6p <<<"$app_table")" "${appdpi[@]}" &&
			isoneof "$(sed -n 4p <<<"$app_table")" "${apparch[@]}"; then
			echo "$dlurl"
			return 0
		fi
	done
	if [ "$n" -eq 2 ] && [ "$dlurl" ]; then
		# only one apk exists, return it
		echo "$dlurl"
		return 0
	fi
	return 1
}
dl_apkmirror() {
	local url=$1 version=${2// /-} output=$3 arch=$4 dpi=$5 is_bundle=false

	if [ -f "${output}.apkm" ]; then
		merge_splits "${output}.apkm" "${output}" || return 1
		return 0
	fi

	if [ "$arch" = "arm-v7a" ]; then arch="armeabi-v7a"; fi
	local resp node app_table apkmname dlurl=""
	apkmname=$($HTMLQ "h1.marginZero" --text <<<"$__APKMIRROR_RESP__")
	apkmname="${apkmname,,}" apkmname="${apkmname// /-}" apkmname="${apkmname//[^a-z0-9-]/}"
	url="${url}/${apkmname}-${version//./-}-release/"
	resp=$(req "$url" -) || return 1
	node=$($HTMLQ "div.table-row.headerFont:nth-last-child(1)" -r "span:nth-child(n+3)" <<<"$resp")
	if [ "$node" ]; then
		for type in APK BUNDLE; do
			if dlurl=$(apkmirror_search "$resp" "$dpi" "$arch" "$type"); then
				if [ "$type" = "BUNDLE" ]; then
					is_bundle=true
				else is_bundle=false; fi
				break 2
			fi
		done
		if [ -z "$dlurl" ]; then return 1; fi
		resp=$(req "$dlurl" -)
	fi
	url=$(echo "$resp" | $HTMLQ --base https://www.apkmirror.com --attribute href "a.btn") || return 1
	url=$(req "$url" - | $HTMLQ --base https://www.apkmirror.com --attribute href "span > a[rel = nofollow]") || return 1

	if [ "$is_bundle" = true ]; then
		req "$url" "${output}.apkm" || return 1
		merge_splits "${output}.apkm" "${output}" || return 1
	else
		req "$url" "${output}" || return 1
	fi
}
get_apkmirror_vers() {
	local vers apkm_resp
	apkm_resp=$(req "https://www.apkmirror.com/uploads/?appcategory=${__APKMIRROR_CAT__}" -)
	vers=$(sed -n 's;.*Version:</span><span class="infoSlide-value">\(.*\) </span>.*;\1;p' <<<"$apkm_resp" | awk '{$1=$1}1')

	vers=$(grep -iv "\(beta\|alpha\)" <<<"$vers")
	local v r_vers=()
	local IFS=$'\n'
	for v in $vers; do
		grep -iq "${v} \(beta\|alpha\)" <<<"$apkm_resp" || r_vers+=("$v")
	done
	echo "${r_vers[*]}"
}
get_apkmirror_pkg_name() { sed -n 's;.*id=\(.*\)" class="accent_color.*;\1;p' <<<"$__APKMIRROR_RESP__"; }
get_apkmirror_resp() {
	__APKMIRROR_RESP__=$(req "${1}" -) || return 1
	__APKMIRROR_CAT__="${1##*/}"
}

# -------------------- archive --------------------
dl_archive() {
	local url=$1 version=$2 output=$3 arch=$4
	local path version=${version// /}

	if [ -f "${output}.apkm" ]; then
		merge_splits "${output}.apkm" "$output" || return 1
		return 0
	fi

	if ! path=$(grep -m1 "${version_f#v}-${arch// /}" <<<"$__ARCHIVE_RESP__"); then
		path=$(grep -m1 "${version_f#v}-all" <<<"$__ARCHIVE_RESP__") || return 1
	fi

	if [ "${path##*.}" = "apkm" ]; then
		req "${url}/${path}" "${output}.apkm" || return 1
		merge_splits "${output}.apkm" "$output" || return 1
	else
		req "${url}/${path}" "${output}" || return 1
	fi
}
get_archive_resp() {
	__ARCHIVE_PKG_NAME__=$(awk -F/ '{print $NF}' <<<"$1")
	local r
	r=$(req "$1" -)
	if [ -z "$r" ]; then return 1; else __ARCHIVE_RESP__=$(sed -n 's;^<a href="\(.*\)"[^"]*;\1;p' <<<"$r"); fi
}
get_archive_vers() { sed 's/^[^-]*-//;s/-\(all\|arm64-v8a\|arm-v7a\)\.\(apk\|apkm\)//g' <<<"$__ARCHIVE_RESP__"; }
get_archive_pkg_name() { echo "$__ARCHIVE_PKG_NAME__"; }

# -------------------- direct --------------------
dl_direct() {
	local url=$1 version=${2// /-} output=$3 arch=$4 _dpi=$5
	if ! grep -q "${version_f#v}-${arch// /}" <<<"$url"; then
		epr "Given direct-dlurl for $output is not compatible. Set proper 'arch' and 'version' options."
		return 1
	fi
	if [ "${url##*.}" = "apkm" ]; then
		req "$url" "${output}.apkm" || return 1
		merge_splits "${output}.apkm" "$output" || return 1
	else
		req "$url" "${output}" || return 1
	fi
}
get_direct_vers() { cut -d- -f2 <<<"$__DIRECT_APKNAME__"; }
get_direct_pkg_name() { cut -d- -f1 <<<"$__DIRECT_APKNAME__"; }
get_direct_resp() { __DIRECT_APKNAME__=$(awk -F/ '{print $NF}' <<<"$1"); }
# --------------------------------------------------

patch_apk() {
	local stock_input=$1 patched_apk=$2 cli_jar=$3 patches_jar=$4
	shift 4
	local -a extra_args=("$@")
	local tmp_files
	tmp_files="$(pwd)/$(mktemp -d -p "$TEMP_DIR")"

	require_signing_keys

	local -a cmd=(java -jar "$cli_jar" patch "$stock_input" -o "$patched_apk" -p "$patches_jar"
		--keystore="$KS_FILE" --keystore-entry-password="$KS_KEY_PASS"
		--keystore-password="$KS_STORE_PASS" --signer="$KS_ALIAS"
		--keystore-entry-alias="$KS_ALIAS" -t "$tmp_files")
	cmd+=("${extra_args[@]}")

	# Log the command with the passwords masked: this output goes to the
	# workflow log, and the keystore secrets must not land there.
	pr "$(show_argv cmd)"

	if "${cmd[@]}"; then [ -f "$patched_apk" ]; else
		rm "$patched_apk" 2>/dev/null || :
		return 1
	fi
	# the CLI signs with v2 only; re-sign with v2+v3 so the APK also carries
	# the rotation-capable scheme (same certificate, no reinstall needed)
	mv -f "$patched_apk" "${patched_apk}.cli-signed"
	if ! sign_apk "${patched_apk}.cli-signed" "$patched_apk"; then
		rm -f "${patched_apk}.cli-signed"
		return 1
	fi
	rm -f "${patched_apk}.cli-signed"
}

check_sig() {
	local file=$1 pkg_name=$2
	local sig
	if ! grep -qF " $pkg_name" sig.txt; then
		echo "no pinned signature for $pkg_name in sig.txt" >&2
		return 1
	fi
	sig=$(java -jar "$APKSIGNER" verify --print-certs "$file" | grep ^Signer | grep SHA-256 | tail -1 | awk '{print $NF}')
	echo "$pkg_name signature: ${sig}"
	grep -qFx "$sig $pkg_name" sig.txt
}

build_rv() {
	# Take the array by name and copy it: build_rv clears a failing
	# args[..._dlurl] entry below, and that must stay local to this call so the
	# caller still has the full config for the next arch.
	local -n _app_args=$1
	local -A args=()
	local _arg_key
	for _arg_key in "${!_app_args[@]}"; do args[$_arg_key]=${_app_args[$_arg_key]}; done
	local version="" pkg_name=""
	local version_mode=${args[version]}
	local app_name=${args[app_name]}
	local app_name_l=${app_name,,}
	app_name_l=${app_name_l// /-}
	local table=${args[table]}
	local dl_from=${args[dl_from]}
	local arch=${args[arch]}
	local arch_f="${arch// /}"

	local p_patcher_args=()
	if [ "${args[excluded_patches]}" ]; then add_patch_args p_patcher_args -d "${args[excluded_patches]}"; fi
	if [ "${args[included_patches]}" ]; then add_patch_args p_patcher_args -e "${args[included_patches]}"; fi
	[ "${args[exclusive_patches]}" = true ] && p_patcher_args+=("--exclusive")

	local tried_dl=()
	if [ "${args[pkg_name]}" ]; then
		pkg_name="${args[pkg_name]}"
	else
		for dl_p in "${DL_SRCS[@]}"; do
			if [ -z "${args[${dl_p}_dlurl]}" ]; then continue; fi
			if ! get_"${dl_p}"_resp "${args[${dl_p}_dlurl]}" || ! pkg_name=$(get_"${dl_p}"_pkg_name); then
				args[${dl_p}_dlurl]=""
				epr "ERROR: Could not find ${table} in ${dl_p}"
				continue
			fi
			tried_dl+=("$dl_p")
			dl_from=$dl_p
			break
		done
	fi

	if [ -z "$pkg_name" ]; then
		epr "empty pkg name, not building ${table}."
		return 0
	fi
	pr "Package name of '${table}' is '$pkg_name'"
	local list_patches

	local is_experimental="false"
	if [ "$version_mode" = "experimental" ]; then is_experimental="true"; fi
	list_patches=$(patches_list "$cli_jar" "$patches_jar" "$pkg_name" "$is_experimental") || return 1
	local get_latest_ver=false
	if isoneof "$version_mode" "auto" "experimental"; then
		if ! version=$(get_patch_last_supported_ver "$list_patches" "$pkg_name" "${args[included_patches]}" "$is_experimental"); then
			epr "get_patch_last_supported_ver failed '$list_patches'"
			return
		elif [ -z "$version" ]; then get_latest_ver="true"; fi
	elif [ "$version_mode" = "latest" ]; then
		get_latest_ver="true"
		p_patcher_args+=("-f")
	else
		version=$version_mode
		p_patcher_args+=("-f")
	fi
	if [ $get_latest_ver = "true" ]; then
		if ! isoneof "$dl_from" "${tried_dl[@]}"; then
			if ! get_"${dl_from}"_resp "${args[${dl_from}_dlurl]}"; then
				abort "ERROR: Could not get '${table}' from '${dl_from}'"
			fi
		fi
		pkgvers=$(get_"${dl_from}"_vers)
		version=$(get_highest_ver <<<"$pkgvers") || version=$(head -1 <<<"$pkgvers")
	fi
	if [ -z "$version" ]; then
		epr "empty version, not building ${table}."
		return 0
	fi

	pr "Choosing version '${version}' for ${table}"
	local version_f=${version// /}
	version_f=${version_f#v}
	local stock_apk="${TEMP_DIR}/${pkg_name}-${version_f}-${arch_f}.apk"
	if [ ! -f "$stock_apk" ]; then
		for dl_p in "${DL_SRCS[@]}"; do
			if [ -z "${args[${dl_p}_dlurl]}" ]; then continue; fi
			pr "Downloading '${table}' from '${dl_p}'"
			if ! isoneof "$dl_p" "${tried_dl[@]}"; then
				if ! get_"${dl_p}"_resp "${args[${dl_p}_dlurl]}"; then
					epr "ERROR: Could not get '${table}' from '${dl_p}'"
					continue
				fi
			fi
			if ! dl_"${dl_p}" "${args[${dl_p}_dlurl]}" "$version" "$stock_apk" "$arch" "${args[dpi]}" "$get_latest_ver"; then
				epr "ERROR: Could not download '${table}' from '${dl_p}' with version '${version}', arch '${arch}', dpi '${args[dpi]}'"
				continue
			fi
			break
		done
		if [ ! -f "$stock_apk" ]; then
			epr "Stock apk not found ($stock_apk)"
			return 1
		fi
	fi

	local sig_op
	if [ -f "${stock_apk}.apkm" ]; then
		rm -rf "${stock_apk}-zip" || :
		unzip -j "${stock_apk}.apkm" -d "${stock_apk}-zip" >/dev/null
		local a="${stock_apk}-zip/base.apk"
		if ! sig_op=$(check_sig "$a" "$pkg_name" 2>&1); then
			epr "Not building $table, apk signature check failed '$a': $sig_op"
			return 1
		fi
		rm -rf "${stock_apk}-zip" || :
	else
		if ! sig_op=$(check_sig "$stock_apk" "$pkg_name" 2>&1); then
			epr "Not building $table, apk signature check failed '$stock_apk': $sig_op"
			return 1
		fi
	fi
	log "${table}: ${version}"
	if [ "${args[patcher_args]}" ]; then
		local _extra_arg
		while IFS= read -r _extra_arg; do
			if [ -n "$_extra_arg" ]; then p_patcher_args+=("$_extra_arg"); fi
		done < <(split_args "${args[patcher_args]}")
	fi

	local microg_patch
	microg_patch=$(grep "^Name: " <<<"$list_patches" | grep -i "gmscore\|microg" || :) microg_patch=${microg_patch#*: }
	if [ -n "$microg_patch" ] && isoneof "$microg_patch" "${p_patcher_args[@]}"; then
		wpr "Cannot include/exclude microg patch as that's done by the builder automatically."
		local -a _kept=()
		local _i=0
		while [ "$_i" -lt "${#p_patcher_args[@]}" ]; do
			if { [ "${p_patcher_args[_i]}" = "-e" ] || [ "${p_patcher_args[_i]}" = "-i" ]; } &&
				[ "${p_patcher_args[$((_i + 1))]-}" = "$microg_patch" ]; then
				_i=$((_i + 2))
				continue
			fi
			_kept+=("${p_patcher_args[_i]}")
			_i=$((_i + 1))
		done
		p_patcher_args=("${_kept[@]}")
	fi

	local patcher_args patched_apk
	local mph_brand_f=${args[mph_brand],,}
	mph_brand_f=${mph_brand_f// /-}
	patcher_args=("${p_patcher_args[@]}")
	pr "Building '${table}'"
	patched_apk="${TEMP_DIR}/${app_name_l}-${mph_brand_f}-${version_f}-${arch_f}.apk"

	if [ -n "$microg_patch" ]; then
		patcher_args+=("-e" "$microg_patch")
	fi

	local stock_apk_to_patch="${stock_apk}.stripped.apk"
	cp -f "$stock_apk" "$stock_apk_to_patch"
	if [ "$arch" = "arm64-v8a" ]; then
		zip -d "$stock_apk_to_patch" "lib/armeabi-v7a/*" "lib/x86_64/*" "lib/x86/*" >/dev/null 2>&1 || :
	elif [ "$arch" = "arm-v7a" ]; then
		zip -d "$stock_apk_to_patch" "lib/arm64-v8a/*" "lib/x86_64/*" "lib/x86/*" >/dev/null 2>&1 || :
	elif [ "$arch" = "x86" ]; then
		zip -d "$stock_apk_to_patch" "lib/arm64-v8a/*" "lib/x86_64/*" "lib/armeabi-v7a/*" >/dev/null 2>&1 || :
	elif [ "$arch" = "x86_64" ]; then
		zip -d "$stock_apk_to_patch" "lib/arm64-v8a/*" "lib/armeabi-v7a/*" "lib/x86/*" >/dev/null 2>&1 || :
	else
		zip -d "$stock_apk_to_patch" "lib/x86_64/*" "lib/x86/*" >/dev/null 2>&1 || :
	fi

	local apk_output="${BUILD_DIR}/${app_name_l}-${mph_brand_f}-v${version_f}-${arch_f}.apk"
	if [ "${NORB:-}" != true ] || { [ ! -f "$patched_apk" ] && [ ! -f "$apk_output" ]; }; then
		if ! patch_apk "$stock_apk_to_patch" "$patched_apk" "${args[cli]}" "${args[ptjar]}" "${patcher_args[@]}"; then
			epr "Building '${table}' failed!"
			return 1
		fi
	fi
	rm "$stock_apk_to_patch"
	if [ "${NORB:-}" != true ] || { [ ! -f "$patched_apk" ] && [ ! -f "$apk_output" ]; }; then
		mv -f "$patched_apk" "$apk_output"
	else
		cp -f "$patched_apk" "$apk_output"
	fi
	pr "Built ${table} (non-root): '$apk_output'"
}

list_args() { tr -d '\t\r' <<<"$1" | tr -s ' ' | sed 's/" "/"\n"/g' | sed 's/\([^"]\)"\([^"]\)/\1'\''\2/g' | grep -v '^$' || :; }

# Split a free-form flag string into argv words, honouring single and double
# quotes, so `-e 'Some Patch' -Ofoo=bar` stays three words. Backslash escapes
# the next character outside single quotes. This replaces shell-evaluating the
# string.
split_args() {
	local s=$1 word='' quote='' c i
	for ((i = 0; i < ${#s}; i++)); do
		c=${s:i:1}
		if [ "$c" = '\' ] && [ "$quote" != "'" ] && [ $((i + 1)) -lt ${#s} ]; then
			i=$((i + 1))
			word+=${s:i:1}
			continue
		fi
		if [ -n "$quote" ]; then
			if [ "$c" = "$quote" ]; then quote=''; else word+=$c; fi
		elif [ "$c" = "'" ] || [ "$c" = '"' ]; then
			quote=$c
		elif [[ "$c" == [[:space:]] ]]; then
			if [ -n "$word" ]; then printf '%s\n' "$word"; word=''; fi
		else
			word+=$c
		fi
	done
	if [ -n "$word" ]; then printf '%s\n' "$word"; fi
	return 0
}

# Print an argv array on one line with the keystore passwords masked, so a
# command can be logged without leaking secrets.
show_argv() {
	local -n _argv=$1
	local -a _shown=()
	local _e
	for _e in "${_argv[@]}"; do
		if [ -n "${KS_STORE_PASS-}" ]; then _e=${_e//"$KS_STORE_PASS"/***}; fi
		if [ -n "${KS_KEY_PASS-}" ]; then _e=${_e//"$KS_KEY_PASS"/***}; fi
		_shown+=("$_e")
	done
	local shown
	shown=$(printf '%q ' "${_shown[@]}")
	printf '%s\n' "${shown% }"
}

# Append "flag name" pairs for a quoted patch list, one pair per name, so names
# containing spaces stay a single argv element instead of being re-split.
add_patch_args() {
	local -n _out=$1
	local flag=$2 name
	while IFS= read -r name; do
		if [ -n "$name" ]; then _out+=("$flag" "$name"); fi
	done < <(split_args "$3")
	return 0
}
