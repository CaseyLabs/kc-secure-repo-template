#!/bin/sh
# Read-only reassessment of the three newest published, stable releases.
set -eu
. ./config/project.cfg
. ./scripts/workflow-policy.sh
repo=${GITHUB_REPOSITORY:-}
[ -n "${repo}" ] || { printf 'GITHUB_REPOSITORY is required\n' >&2; exit 1; }
[ -n "${GH_TOKEN:-}" ] || { printf 'GH_TOKEN with contents:read is required\n' >&2; exit 1; }
output_dir=${REASSESS_OUTPUT_DIR:-.tmp/reassessment}
mkdir -p "${output_dir}"
image=${DEV_SCAN_GRYPE_IMAGE_LOCK}
require_pinned_lock DEV_SCAN_GRYPE_IMAGE_LOCK "${image}" 'reassess published releases'
failed=false
scanner_tmp=$(mktemp -d)
trap 'rm -rf "${scanner_tmp}"' EXIT
trap 'exit 1' HUP INT TERM

# A missing asset alone cannot distinguish a legacy release from lost evidence.
# Read the whole manifest, including entries after SPDX. Return only a digest,
# never a downloaded path for the host to open.
legacy_spdx_digest() {
	gh release download "$1" --repo "$repo" --pattern SHA256SUMS --dir "$release_dir" --clobber >&2 || return 1
	awk '
		length($1) != 64 || $0 !~ /^[0-9a-f]+ [ *][^[:space:][:cntrl:]]+$/ { invalid = 1; exit }
		{
			# Strip the optional binary marker and directory prefix.
			name = substr($0, 67)
			sub(/^.*\//, "", name)
			if (name == "template.cdx.json") { invalid = 1; exit }
			if (name == "template.spdx.json") { digest = $1; count++ }
		}
		END {
			if (invalid || count != 1) exit 1
			print digest
		}
	' "$release_dir/SHA256SUMS"
}

# The release list is read-only; findings are retained in this workflow's
# artifact and require human triage before any quarantine or replacement.
if ! gh release list --repo "${repo}" --limit 100 --json tagName,isDraft,isPrerelease,publishedAt >"${scanner_tmp}/releases.json"; then
	printf 'failed to list releases for %s\n' "${repo}" >&2
	exit 1
fi
jq -r '[.[] | select(.isDraft == false and .isPrerelease == false)] | sort_by(.publishedAt) | reverse | .[:3] | .[].tagName' \
	"${scanner_tmp}/releases.json" >"${output_dir}/tags.txt"
while IFS= read -r tag; do
	[ -n "${tag}" ] || continue
	case "${tag}" in *[!A-Za-z0-9._-]*) printf 'invalid release tag from API\n' >&2; exit 1 ;; esac
	release_dir="${output_dir}/${tag}"
	mkdir -p "${release_dir}"
	# Prefer the CycloneDX SBOM: from SPDX, grype cannot match GitHub Action
	# advisories (the purl loses the github-action package type). Releases made
	# before make dist wrote it only have the SPDX SBOM; scan that and say what
	# it cannot cover, rather than skip the release.
	# Only confirmed absence permits reduced coverage. A failed metadata
	# request or download must never downgrade a current release to SPDX.
	if ! gh release view "$tag" --repo "$repo" --json assets >"$scanner_tmp/assets.json" ||
		! sbom=$(jq -er '[.assets[].name] |
			if index("template.cdx.json") then "template.cdx.json"
			elif index("template.spdx.json") and index("SHA256SUMS") then "template.spdx.json"
			else error("missing retained SBOM") end' "$scanner_tmp/assets.json"); then
		printf 'cannot select retained SBOM for %s; need CycloneDX or SPDX with SHA256SUMS\n' "$tag" >&2
		failed=true
		continue
	fi
	if [ "$sbom" = template.spdx.json ] && ! digest=$(legacy_spdx_digest "$tag"); then
		printf 'cannot confirm legacy SPDX fallback for %s; check SHA256SUMS for missing CycloneDX evidence\n' "$tag" >&2
		failed=true
		continue
	fi
	if ! gh release download "$tag" --repo "$repo" --pattern "$sbom" --dir "$release_dir" --clobber; then
		printf 'failed to download %s for %s\n' "$sbom" "$tag" >&2
		failed=true
		continue
	fi
	if [ "$sbom" = template.spdx.json ]; then
		if ! printf '%s  %s\n' "$digest" "$release_dir/$sbom" | sha256sum -c - >/dev/null; then
			printf 'SPDX checksum verification failed for %s\n' "$tag" >&2
			failed=true
			continue
		fi
		printf 'warning: %s has no CycloneDX SBOM; scanning its SPDX SBOM, which cannot match GitHub Action advisories\n' "$tag" >&2
	fi
	# The scanner runs nonroot, so give its database and scratch files a
	# writable mount instead of relying on the image's root-owned /tmp.
	if ! docker run --rm --user "$(id -u):$(id -g)" --network=bridge \
		--cap-drop=ALL --security-opt=no-new-privileges:true \
		-e HOME=/tmp -e XDG_CACHE_HOME=/tmp/cache -e GRYPE_DB_CACHE_DIR=/tmp/grype-db \
		-v "${scanner_tmp}:/tmp" \
		-v "$(pwd)/${release_dir}:/evidence:ro" "${image}" \
		"sbom:/evidence/${sbom}" --fail-on critical -o table >"${release_dir}/grype-report.txt"; then
		printf 'new critical finding or scanner failure for %s\n' "${tag}" >&2
		failed=true
	fi
done <"${output_dir}/tags.txt"
[ "${failed}" = false ]
