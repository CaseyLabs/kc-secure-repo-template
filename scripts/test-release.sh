#!/bin/sh
# Focused behavior checks; invoked inside the disposable template test copy.
set -eu
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
test_dir=$(mktemp -d)
trap 'rm -rf "${test_dir}"' EXIT
trap 'exit 1' HUP INT TERM

ENABLE_SBOM=false ENABLE_GRYPE=false sh scripts/release-policy.sh || fail 'local disabled scans should pass'
if RELEASE_PUBLICATION=true RELEASE_TAG=v1.2.3 ENABLE_SBOM=false ENABLE_GRYPE=false \
	RELEASE_EXCEPTION_FILE="${test_dir}/missing" sh scripts/release-policy.sh >/dev/null 2>&1; then
	fail 'publication without exception passed'
fi
cat >"${test_dir}/exception" <<'EOF'
RELEASE_EXCEPTION_ID='TEST-1'
RELEASE_EXCEPTION_OWNER='maintainer'
RELEASE_EXCEPTION_RATIONALE='scanner outage'
RELEASE_EXCEPTION_RISK='unscanned archive'
RELEASE_EXCEPTION_APPROVAL='reviewed change'
RELEASE_EXCEPTION_COMPENSATING='independent scan'
RELEASE_EXCEPTION_EXPIRES='2099-01-01'
RELEASE_EXCEPTION_TAG='v1.2.3'
RELEASE_EXCEPTION_CONTROLS='sbom grype'
EOF
RELEASE_PUBLICATION=true RELEASE_TAG=v1.2.3 ENABLE_SBOM=false ENABLE_GRYPE=false \
	RELEASE_EXCEPTION_FILE="${test_dir}/exception" sh scripts/release-policy.sh >/dev/null || fail 'valid exception failed'
# Supported thresholds remain valid when either or both scans are disabled.
for severity in critical high medium low negligible; do
	for sbom in true false; do
		ENABLE_SBOM=${sbom} ENABLE_GRYPE=false GRYPE_FAIL_ON=${severity} \
			sh scripts/release-policy.sh || fail 'local disabled scans rejected supported severity'
		RELEASE_PUBLICATION=true RELEASE_TAG=v1.2.3 ENABLE_SBOM=${sbom} \
			ENABLE_GRYPE=false GRYPE_FAIL_ON=${severity} \
			RELEASE_EXCEPTION_FILE="${test_dir}/exception" sh scripts/release-policy.sh >/dev/null ||
			fail 'valid exception rejected supported severity'
	done
done
if ENABLE_SBOM=false ENABLE_GRYPE=false GRYPE_FAIL_ON=invalid \
	sh scripts/release-policy.sh >/dev/null 2>&1; then
	fail 'invalid severity passed with disabled scans'
fi
if ENABLE_SBOM=false ENABLE_GRYPE=true sh scripts/release-policy.sh >/dev/null 2>&1; then
	fail 'Grype without SBOM passed'
fi

if RELEASE_PUBLICATION=true RELEASE_TAG=v2.0.0 ENABLE_SBOM=false ENABLE_GRYPE=false \
	RELEASE_EXCEPTION_FILE="${test_dir}/exception" sh scripts/release-policy.sh >/dev/null 2>&1; then
	fail 'wrong-tag exception passed'
fi
sed 's/2099-01-01/2000-01-01/' "${test_dir}/exception" >"${test_dir}/expired"
if RELEASE_PUBLICATION=true RELEASE_TAG=v1.2.3 ENABLE_SBOM=false ENABLE_GRYPE=false \
	RELEASE_EXCEPTION_FILE="${test_dir}/expired" sh scripts/release-policy.sh >/dev/null 2>&1; then
	fail 'expired exception passed'
fi
sed "s/2099-01-01/$(date -u +%F)/" "${test_dir}/exception" >"${test_dir}/expires-today"
if RELEASE_PUBLICATION=true RELEASE_TAG=v1.2.3 ENABLE_SBOM=false ENABLE_GRYPE=false \
	RELEASE_EXCEPTION_FILE="${test_dir}/expires-today" sh scripts/release-policy.sh >/dev/null 2>&1; then
	fail 'exception expiring today passed'
fi
printf 'ENABLE_SBOM=false\nENABLE_GRYPE=false\n' >"${test_dir}/disabled.cfg"
if RELEASE_PUBLICATION=true RELEASE_TAG=v1.2.3 \
	RELEASE_EXCEPTION_FILE="${test_dir}/missing" \
	sh scripts/dist.sh "${test_dir}/disabled.cfg" >/dev/null 2>&1; then
	fail 'config-file scanner defaults bypassed publication policy'
fi

# Run the real archive generator with Docker stubbed inside this container.
# Isolate packaging so evidence from an earlier run cannot satisfy this check.
mkdir -p "${test_dir}/packaging" "${test_dir}/packaging-bin"
sh scripts/template.sh files >"${test_dir}/files"
tar -cf "${test_dir}/repo.tar" -T "${test_dir}/files"
tar -xf "${test_dir}/repo.tar" -C "${test_dir}/packaging"
cat >"${test_dir}/packaging-bin/docker" <<'EOF'
#!/bin/sh
case "$1" in
build) exit 0 ;;
run) exec sh scripts/template.sh release ;;
*) exit 1 ;;
esac
EOF
chmod +x "${test_dir}/packaging-bin/docker"
(
	cd "${test_dir}/packaging"
	# This stub only packages the archive. Keep the image scan out of this
	# disposable copy even when the source project enables it.
	printf '%s\n' 'PROJECT_SCAN_IMAGE_VULNS=false' >>config/project.cfg
	for evidence_dir in dist ./dist custom-evidence; do
		PATH="${test_dir}/packaging-bin:${PATH}" ENABLE_SBOM=false ENABLE_GRYPE=false \
			RELEASE_INTEGRITY_DIST_DIR=${evidence_dir} make dist >/dev/null || exit 1
		cmp dist/template-manifest.txt "${evidence_dir}/template-manifest.txt" || exit 1
		sha256sum -c "${evidence_dir}/SHA256SUMS" >/dev/null || exit 1
	done
) || fail 'packaging evidence manifest or checksums failed'

# A fake make records the bounded sequence without requiring a second Docker
# build in this focused test. Production template mode tests real Docker.
# `make test TEST_MODE=...` exports TEST_MODE to this script; clear it so the
# log records only what validate-release-archive.sh itself sets per command.
unset TEST_MODE
mkdir -p "${test_dir}/source/scripts" "${test_dir}/source/config" "${test_dir}/source/src" "${test_dir}/bin"
touch "${test_dir}/source/Makefile" "${test_dir}/source/Dockerfile" \
	"${test_dir}/source/config/project.cfg" "${test_dir}/source/scripts/build.sh" \
	"${test_dir}/source/scripts/test.sh"
tar -czf "${test_dir}/archive.tar.gz" -C "${test_dir}/source" .
cat >"${test_dir}/bin/make" <<'EOF'
#!/bin/sh
printf '%s %s\n' "${TEST_MODE:-default}" "$*" >>"${MAKE_LOG}"
if [ "${MAKE_FAIL:-false}" = true ]; then
	exit 42
fi
if [ "${MAKE_MUTATE:-false}" = true ]; then
	printf x >>"${ARCHIVE_TO_MUTATE}"
fi
EOF
chmod +x "${test_dir}/bin/make"
PATH="${test_dir}/bin:${PATH}" MAKE_LOG="${test_dir}/make.log" \
	sh scripts/validate-release-archive.sh "${test_dir}/archive.tar.gz" >/dev/null || fail 'valid archive failed'
[ "$(cat "${test_dir}/make.log")" = "$(printf 'default build\nsrc test')" ] || fail 'archive validation invoked wrong commands'
if PATH="${test_dir}/bin:${PATH}" MAKE_LOG="${test_dir}/make.log" MAKE_FAIL=true \
	sh scripts/validate-release-archive.sh "${test_dir}/archive.tar.gz" >/dev/null 2>&1; then
	fail 'build failure did not block archive validation'
fi
if PATH="${test_dir}/bin:${PATH}" MAKE_LOG="${test_dir}/make.log" MAKE_MUTATE=true \
	ARCHIVE_TO_MUTATE="${test_dir}/archive.tar.gz" \
	sh scripts/validate-release-archive.sh "${test_dir}/archive.tar.gz" >/dev/null 2>&1; then
	fail 'changed archive was accepted'
fi
# Release enumeration errors must fail the scheduled reassessment even when
# jq would otherwise treat an empty API response as an empty release list.
cat >"${test_dir}/bin/gh" <<'EOF'
#!/bin/sh
printf '[]\n'
exit 42
EOF
chmod +x "${test_dir}/bin/gh"
if PATH="${test_dir}/bin:${PATH}" GITHUB_REPOSITORY=example/repo GH_TOKEN=test-token \
	REASSESS_OUTPUT_DIR="${test_dir}/reassessment" \
	sh scripts/reassess-releases.sh >"${test_dir}/reassess-stdout" 2>"${test_dir}/reassess-stderr"; then
	fail 'failed release enumeration passed reassessment'
fi
grep -q 'failed to list releases' "${test_dir}/reassess-stderr" || fail 'release enumeration failure was not explained'
cat >"${test_dir}/bin/gh" <<'EOF'
#!/bin/sh
printf '[]\n'
EOF
chmod +x "${test_dir}/bin/gh"
PATH="${test_dir}/bin:${PATH}" GITHUB_REPOSITORY=example/repo GH_TOKEN=test-token \
	REASSESS_OUTPUT_DIR="${test_dir}/reassessment" \
	sh scripts/reassess-releases.sh >/dev/null || fail 'empty release list should pass reassessment'
[ ! -s "${test_dir}/reassessment/tags.txt" ] || fail 'empty release list produced tags'
# Reassessment scans each release's CycloneDX SBOM, because grype cannot match
# GitHub Action advisories from SPDX. Releases published before the CycloneDX
# SBOM existed fall back to their SPDX SBOM, with a warning that says so.
cat >"${test_dir}/bin/gh" <<'EOF'
#!/bin/sh
case "$1 $2" in
'release list') printf '%s\n' '[{"tagName":"v2.0.0","isDraft":false,"isPrerelease":false,"publishedAt":"2026-12-01T00:00:00Z"},{"tagName":"v1.0.0","isDraft":false,"isPrerelease":false,"publishedAt":"2026-01-01T00:00:00Z"}]' ;;
'release view')
	case "${FAIL_STAGE:-}:$3" in
	metadata:v2.0.0) exit 1 ;;
	missing:v2.0.0) echo '{"assets":[]}' ;;
	no-manifest:v2.0.0) echo '{"assets":[{"name":"template.spdx.json"}]}' ;;
	lost-cdx:* | binary-cdx:* | sums-error:* | malformed:* | duplicate:* | unlisted:* | mismatch:* | *:v1.0.0)
		echo '{"assets":[{"name":"SHA256SUMS"},{"name":"template.spdx.json"}]}' ;;
	*) echo '{"assets":[{"name":"template.cdx.json"},{"name":"template.spdx.json"}]}' ;;
	esac
	;;
'release download')
	tag=$3
	shift 3
	while [ "$#" -gt 0 ]; do
		case "$1" in
		--pattern) pattern=$2; shift ;;
		--dir) dir=$2; shift ;;
		esac
		shift
	done
	[ "${FAIL_STAGE:-}" = download ] && [ "$pattern" = template.cdx.json ] && exit 1
	if [ "$pattern" = SHA256SUMS ]; then
		echo 'Downloaded SHA256SUMS'
		stage=${FAIL_STAGE:-}
		[ "$tag" = v1.0.0 ] && stage=legacy
		# The mock SBOM is empty. Use the release generator's dist/ paths.
		digest=$(sha256sum </dev/null)
		digest=${digest%% *}
		case "$stage" in
		sums-error | no-manifest) exit 1 ;;
		unlisted) printf '%s  dist/grype-report.txt\n' "$digest" ;;
		mismatch) printf '%064d  dist/template.spdx.json\n' 0 ;;
		*)
			printf '%s  dist/template.spdx.json\n' "$digest"
			case "$stage" in
			lost-cdx) printf '%s  dist/template.cdx.json\n' "$digest" ;;
			binary-cdx) printf '%s *template.cdx.json\n' "$digest" ;;
			duplicate) printf '%s  template.spdx.json\n' "$digest" ;;
			malformed) echo 'broken checksum' ;;
			esac
			;;
		esac >"$dir/$pattern"
		exit 0
	fi
	# v1.0.0 predates the CycloneDX SBOM.
	[ "${tag}" = v1.0.0 ] && [ "${pattern}" = template.cdx.json ] && exit 1
	: >"${dir}/${pattern}"
	;;
*) exit 1 ;;
esac
EOF
cat >"${test_dir}/bin/docker" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"${DOCKER_LOG}"
EOF
chmod +x "${test_dir}/bin/gh" "${test_dir}/bin/docker"
: >"${test_dir}/docker.log"
PATH="${test_dir}/bin:${PATH}" GITHUB_REPOSITORY=example/repo GH_TOKEN=test-token DOCKER_LOG="${test_dir}/docker.log" \
	REASSESS_OUTPUT_DIR="${test_dir}/reassessment-sboms" \
	sh scripts/reassess-releases.sh >/dev/null 2>"${test_dir}/reassess-sbom-stderr" || fail 'reassessment should pass when each release has an SBOM'
grep -Fq 'sbom:/evidence/template.cdx.json' "${test_dir}/docker.log" || fail 'reassessment should scan the CycloneDX SBOM when the release has one'
grep -Fq 'sbom:/evidence/template.spdx.json' "${test_dir}/docker.log" || fail 'reassessment should fall back to the SPDX SBOM for older releases'
[ "$(grep -c 'sbom:' "${test_dir}/docker.log")" -eq 2 ] || fail 'reassessment should scan exactly one SBOM per release'
grep -Fq 'v1.0.0 has no CycloneDX SBOM' "${test_dir}/reassess-sbom-stderr" || fail 'the SPDX fallback should warn that GitHub Action advisories are not matched'
! grep -Fq 'improperly formatted' "${test_dir}/reassess-sbom-stderr" || fail 'download output must not enter the checksum input'
! grep -Fq 'v2.0.0 has no CycloneDX SBOM' "${test_dir}/reassess-sbom-stderr" || fail 'a release with a CycloneDX SBOM should not warn'
for stage in metadata missing download lost-cdx binary-cdx no-manifest sums-error malformed duplicate unlisted mismatch; do
	: >"${test_dir}/docker.log"
	if PATH="${test_dir}/bin:${PATH}" GITHUB_REPOSITORY=example/repo GH_TOKEN=test-token DOCKER_LOG="${test_dir}/docker.log" \
		FAIL_STAGE="$stage" REASSESS_OUTPUT_DIR="${test_dir}/reassessment-sboms" \
		sh scripts/reassess-releases.sh >/dev/null 2>&1; then
		fail "reassessment should fail on $stage errors"
	fi
	! grep -Fq '/v2.0.0:/evidence' "${test_dir}/docker.log" || fail 'failed release must not be scanned with fallback or stale evidence'
	grep -Fq '/v1.0.0:/evidence' "${test_dir}/docker.log" || fail 'remaining releases should still be scanned'
done
printf 'release policy and archive validation checks passed\n'
