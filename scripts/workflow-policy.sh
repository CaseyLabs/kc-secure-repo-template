#!/bin/sh
# Shared workflow checks used by make scan and behavioral regression tests.

# True when an image reference is pinned by a full sha256 digest. build.sh,
# scan.sh, and the runtime image policy share this one pattern.
is_digest_pinned() {
	printf '%s\n' "$1" | grep -Eq '^[^@]+@sha256:[a-f0-9]{64}$'
}

# Exit unless lock $1 (holding value $2) is digest-pinned; $3 says what needs it.
require_pinned_lock() {
	is_digest_pinned "$2" || {
		printf '%s must be pinned by digest to %s; run make update\n' "$1" "$3" >&2
		exit 1
	}
}

# Return non-zero unless every non-empty `*_IMAGE_LOCK` in lock file $1 is
# digest-pinned, naming each offender. make scan runs this up front, so a lock
# for a tool that no scan step runs (Renovate, Terraform, kubectl, ...) is
# checked too. A blank lock means an optional image is turned off, so it passes.
# DEV_PACKAGE_SNAPSHOT_LOCK is a timestamp, not an image, so it is not checked.
check_image_locks_pinned() {
	[ -f "$1" ] || {
		printf 'missing image lock file %s; run make update\n' "$1" >&2
		return 1
	}
	locks_ok=true
	# Check the generated assignment syntax before extracting values. Filtering
	# only matching assignments would silently skip edited, unpinned locks.
	while IFS= read -r line || [ -n "$line" ]; do
		case "$line" in
		'' | '#'* ) continue ;;
		*_IMAGE_LOCK*) ;;
		*) continue ;;
		esac
		if ! printf '%s\n' "$line" | grep -Eq "^[A-Z0-9_]+_IMAGE_LOCK='[^']*'$"; then
			printf 'invalid image lock assignment in %s; run make update\n' "$1" >&2
			locks_ok=false
			continue
		fi
		lock_name=${line%%=*}
		lock_value=${line#*=\'}
		lock_value=${lock_value%\'}
		[ -n "$lock_value" ] || continue
		is_digest_pinned "${lock_value}" && continue
		printf '%s must be pinned by digest in %s; run make update\n' "${lock_name}" "$1" >&2
		locks_ok=false
	done <"$1"
	[ "${locks_ok}" = true ]
}

# Exit unless both runtime locks are digest-pinned when Dockerfile target $1 is
# not dev; $2 says what needs them. Any target but dev may build on the runtime
# stages, including a derived stage `FROM runtime`, so none may fall back to the
# mutable default tags. Dockerfile ancestry is not parsed on purpose. Callers
# pass each lock as a RUNTIME_* build arg for every target whenever it is set
# (BuildKit skips stages the target does not use), and omit a blank one (allowed
# only for dev): an empty --build-arg would override an `ARG X=default` and
# leave a blank FROM, which BuildKit rejects in every stage.
require_runtime_locks() {
	[ "$1" = dev ] && return 0
	require_pinned_lock DEV_GO_IMAGE_LOCK "${DEV_GO_IMAGE_LOCK:-}" "$2"
	require_pinned_lock DEV_DISTROLESS_STATIC_IMAGE_LOCK "${DEV_DISTROLESS_STATIC_IMAGE_LOCK:-}" "$2"
}

# Print the RUNTIME_* --build-arg words for each runtime lock that is set, for
# unquoted use in a docker build command line. A blank lock is left out: an
# empty --build-arg would override the Dockerfile's `ARG X=default` and leave a
# blank FROM (see require_runtime_locks). Lock values are image references and
# never contain spaces, so word splitting is safe here.
runtime_build_args() {
	[ -z "${DEV_GO_IMAGE_LOCK:-}" ] || printf ' --build-arg RUNTIME_BUILD_IMAGE=%s' "${DEV_GO_IMAGE_LOCK}"
	[ -z "${DEV_DISTROLESS_STATIC_IMAGE_LOCK:-}" ] || printf ' --build-arg RUNTIME_BASE_IMAGE=%s' "${DEV_DISTROLESS_STATIC_IMAGE_LOCK}"
}

# Build target $2 of Dockerfile $1 as image $3 with the pinned dev and runtime
# build args. make scan and make dist share this so their args never drift;
# callers check the runtime locks first with require_runtime_locks. GitHub
# Actions can opt into a Buildx cache through DOCKER_BUILD_EXTRA_ARGS without
# changing local defaults.
build_project_image() {
	build_command=build
	[ -z "${DOCKER_BUILD_EXTRA_ARGS:-}" ] || build_command="buildx build --load ${DOCKER_BUILD_EXTRA_ARGS}"
	# shellcheck disable=SC2046,SC2086
	docker ${build_command} \
		--build-arg DEV_BASE_IMAGE="${DEV_BASE_IMAGE_LOCK:-${DEV_BASE_IMAGE}}" \
		--build-arg DEV_PACKAGE_SNAPSHOT="${DEV_PACKAGE_SNAPSHOT_LOCK}" \
		--build-arg DEBIAN_APT_SNAPSHOT="${DEV_PACKAGE_SNAPSHOT_LOCK}" \
		$(runtime_build_args) \
		--target "$2" \
		-f "$1" \
		-t "$3" .
}

# Read the opt-in runtime image vulnerability scan settings that make scan and
# make dist share. PROJECT_SCAN_IMAGE_VULNS is off unless set to true; anything
# but true/false exits, so a typo such as TRUE or 1 cannot silently leave this
# security check off. The target defaults to the distroless runtime stage; the
# dev image carries toolchains on purpose, so it is not a sensible target. A
# per-invocation tag keeps two checkouts on one Docker host from scanning each
# other's image; cleanup_image_scan removes it again.
load_image_scan_settings() {
	scan_image_vulns=${PROJECT_SCAN_IMAGE_VULNS-false}
	case "${scan_image_vulns}" in
	true | false) ;;
	*)
		printf 'PROJECT_SCAN_IMAGE_VULNS must be true or false, not %s\n' "${scan_image_vulns}" >&2
		exit 1
		;;
	esac
	scan_image_target=${PROJECT_SCAN_IMAGE_TARGET:-runtime}
	scan_image_tag=''
	scan_image_built=false
	scan_image_tar=''
}

# Run the pinned Trivy image with the hardening and output settings every Trivy
# run shares: non-root user, no capabilities, no privilege escalation, a cache
# in the Docker home, HIGH/CRITICAL findings only, non-zero exit on a finding,
# and no version check. Arguments before `--` are extra `docker run` options
# (network, mounts, working directory); arguments after it are the Trivy
# subcommand, flags and target. The loop rebuilds "$@" in place, swapping the
# `--` for the image, so every argument keeps its own quoting (POSIX sh has no
# arrays). Trivy accepts flags after the target, so the shared flags go last.
# Callers set the docker_* user and home variables, as scan.sh and dist.sh do.
run_trivy() {
	require_pinned_lock DEV_SCAN_TRIVY_IMAGE_LOCK "${DEV_SCAN_TRIVY_IMAGE_LOCK:-}" 'run trivy'
	trivy_args_left=$#
	trivy_image_added=false
	while [ "${trivy_args_left}" -gt 0 ]; do
		trivy_arg=$1
		shift
		if [ "${trivy_arg}" = -- ] && [ "${trivy_image_added}" = false ]; then
			set -- "$@" "${DEV_SCAN_TRIVY_IMAGE_LOCK}"
			trivy_image_added=true
		else
			set -- "$@" "${trivy_arg}"
		fi
		trivy_args_left=$((trivy_args_left - 1))
	done
	[ "${trivy_image_added}" = true ] || {
		printf 'run_trivy needs -- between docker options and Trivy arguments\n' >&2
		return 1
	}
	docker run --rm --user "${docker_uid}:${docker_gid}" \
		--cap-drop=ALL \
		--security-opt=no-new-privileges:true \
		-e HOME="${docker_home}" \
		-e XDG_CACHE_HOME="${docker_cache_home}" \
		-e TRIVY_CACHE_DIR="${docker_cache_home}/trivy" \
		-v "${docker_home_source}:${docker_home}" \
		"$@" \
		--severity HIGH,CRITICAL \
		--exit-code 1 \
		--skip-version-check
}

# Build the scan target from Dockerfile $1, save it to a tarball, and scan it
# with Trivy for HIGH/CRITICAL vulnerabilities. Only Trivy's report goes to
# stdout (build and save output go to stderr), so make dist can keep the report
# as release evidence. Returns non-zero on a build failure or a finding. Each
# step checks its own status, because callers run this inside `if`, where
# `set -e` does not apply. Callers check the target's runtime locks first
# (require_runtime_locks) and run cleanup_image_scan on exit.
scan_project_image_vulns() {
	# Reserve a random suffix before building so even identical project names
	# on a shared Docker daemon have separate build, save and cleanup targets.
	scan_image_tar=$(mktemp "${docker_tmpdir}/scan-image.XXXXXXXXXXXX") || return 1
	scan_image_tag="${PROJECT_NAME:-kc-secure-template}-vuln-scan:${scan_image_tar##*/}"
	# Set before the build so cleanup also removes a partly built image.
	scan_image_built=true
	build_project_image "$1" "${scan_image_target}" "${scan_image_tag}" >&2 || return 1
	docker save -o "${scan_image_tar}" "${scan_image_tag}" >&2 || return 1
	# Unlike the other scanners, Trivy needs network access here to fetch its
	# vulnerability database. So it gets only the tarball and the reviewed ignore
	# file, read-only, plus its own cache in the Docker home, not the shared temp
	# directory.
	run_trivy \
		-v "${scan_image_tar}:/scan/image.tar:ro" \
		-v "$(pwd)/config/.trivyignore:/scan/.trivyignore:ro" \
		-- \
		image \
		--input /scan/image.tar \
		--ignorefile /scan/.trivyignore \
		--scanners vuln
}

# Remove the image scan's tarball and image; for EXIT traps. The tarball can be
# large, so it goes whether the scan passed or failed. A failed image removal
# is reported but does not fail cleanup: the image may never have been built,
# and under `set -e` an unguarded failure would end the caller's cleanup early
# and replace its exit status.
cleanup_image_scan() {
	[ -z "${scan_image_tar:-}" ] || rm -f "${scan_image_tar}"
	if [ "${scan_image_built:-false}" = true ]; then
		docker image rm "${scan_image_tag}" >/dev/null ||
			printf 'warning: could not remove scan image %s\n' "${scan_image_tag}" >&2
	fi
}

# Exit when the legacy builder is requested, and otherwise force BuildKit.
# Without BuildKit, `docker build --target dev` still builds every stage above
# `dev` in the Dockerfile, including the optional runtime stages from their
# mutable fallback tags. Docker reads DOCKER_BUILDKIT as a boolean, so every
# false spelling it accepts is refused. Exporting DOCKER_BUILDKIT=1 also stops a
# daemon configured with `features.buildkit=false` from picking the builder.
require_buildkit() {
	case "${DOCKER_BUILDKIT-}" in
	0 | f | F | false | FALSE | False)
		printf '%s requires BuildKit; unset DOCKER_BUILDKIT=%s to use the default builder\n' "$1" "${DOCKER_BUILDKIT}" >&2
		exit 1
		;;
	esac
	DOCKER_BUILDKIT=1
	export DOCKER_BUILDKIT
}

# Read every external GitHub Action reference from workflow files.
list_workflow_entries() {
	for workflow in .github/workflows/*.yml; do
		awk -v workflow="${workflow}" '
			/^[[:space:]]*-[[:space:]]+uses:[[:space:]]+/ || /^[[:space:]]+uses:[[:space:]]+/ {
				ref = $0
				sub(/^[[:space:]]*-[[:space:]]+uses:[[:space:]]+/, "", ref)
				sub(/^[[:space:]]*uses:[[:space:]]+/, "", ref)
				comment = ""
				if (match(ref, /[[:space:]]+#.*$/)) {
					comment = substr(ref, RSTART + 1)
					sub(/^[[:space:]]+/, "", comment)
					sub(/^#[[:space:]]*/, "", comment)
					sub(/[[:space:]]+$/, "", comment)
					sub(/[[:space:]]+#.*$/, "", ref)
				}
				sub(/[[:space:]]+$/, "", ref)
				if (ref ~ /^(\.\/|\.\.\/)/) {
					next
				}
				printf "%s\t%s\t%s\n", workflow, ref, comment
			}
		' "${workflow}"
	done
}

# zizmor's unpinned-uses audit rejects any action ref that is not a full commit
# SHA (see run_workflow_security_scan). This check adds the template-only rule
# that each pinned SHA keeps a reviewed "# vX.Y.Z" release tag comment, so
# reviewers and Dependabot can see which release the SHA should match.
check_workflow_action_pins() {
	list_workflow_entries | while IFS="$(printf '\t')" read -r workflow ref comment; do
		case "${comment}" in
		v*) ;;
		*)
			printf '%s must keep a reviewed release tag comment for %s\n' "${workflow}" "${ref}" >&2
			exit 1
			;;
		esac
	done
}

# Require every workflow to opt into only the token scopes it needs. This avoids
# old repository defaults silently granting write-scoped GITHUB_TOKEN access.
# Kept alongside zizmor: its excessive-permissions audit accepts a workflow
# whose jobs each set permissions without a top-level block.
check_workflow_permissions_policy() {
	for workflow in .github/workflows/*.yml; do
		if ! grep -Eq '^permissions:[[:space:]]*($|[{])' "${workflow}"; then
			printf '%s: missing top-level permissions block; set explicit workflow permissions\n' "${workflow}" >&2
			return 1
		fi
	done
}

# zizmor's dangerous-triggers audit rejects pull_request_target and workflow_run.
# It does not flag issue_comment, which lets any commenter start a run, so the
# template keeps that ban here. A derived repository that needs comment-driven
# automation should add a reviewed, metadata-only workflow and adjust this check.
check_workflow_trigger_policy() {
	awk '
		{
			line = $0
			sub(/[[:space:]]+#.*$/, "", line)
			if (line ~ /(^|[^A-Za-z0-9_-])issue_comment([^A-Za-z0-9_-]|$)/) {
				printf "%s:%d: issue_comment is not allowed in template workflows\n", FILENAME, FNR
				found = 1
			}
		}
		END {
			exit found ? 1 : 0
		}
	' .github/workflows/*.yml
}

# Run zizmor, the GitHub Actions security analyzer, against workflows and local
# actions under the given directory. Its audits cover the rules this file used
# to reimplement in awk: full-SHA action pins (unpinned-uses), privileged
# triggers (dangerous-triggers), untrusted metadata in run steps
# (template-injection), and missing token scopes (excessive-permissions).
# --offline keeps results deterministic, so the scanner also gets no network,
# and the checkout is mounted read-only because zizmor only reads it.
# --no-config stops a checked-in zizmor.yml from disabling audits; inline
# ignore comments are rejected separately by check_workflow_scanner_suppressions.
# Usage: run_workflow_security_scan <digest-pinned image> <directory>
run_workflow_security_scan() {
	docker run --rm --user "${docker_uid:-$(id -u)}:${docker_gid:-$(id -g)}" \
		--cap-drop=ALL \
		--security-opt=no-new-privileges:true \
		--network=none \
		-e HOME=/tmp \
		-v "$2:/workspace:ro" \
		-w /workspace \
		"$1" \
		--offline \
		--strict-collection \
		--collect=workflows,actions \
		--persona=regular \
		--no-config \
		.
}

# zizmor honors inline "# zizmor: ignore[audit]" comments and has no flag to turn
# them off, so a pull request could silence the audits above from inside the file
# it changes. Reject them in workflows and local actions; a derived repository
# that needs a reviewed suppression should record it in run_workflow_security_scan
# instead (see docs/github-ci.md).
check_workflow_scanner_suppressions() {
	hits=$(find . \( -path ./.git -o -path ./.cache -o -path ./.tmp -o -path ./dist \) -prune -o \
		-type f \( -path './.github/workflows/*.yml' -o -path './.github/workflows/*.yaml' -o -name action.yml -o -name action.yaml \) \
		-exec grep -Hn 'zizmor:[[:space:]]*ignore' {} +) || true
	[ -z "${hits}" ] && return 0
	printf '%s\n' "${hits}" >&2
	printf 'inline zizmor ignore is not allowed in template workflows\n' >&2
	return 1
}

# Print the FROM line and instructions of Dockerfile stage $1 from file $2.
# Dockerfile keywords and stage names are case-insensitive, so match on lowercase.
print_dockerfile_stage() {
	awk -v stage="$1" '
		{ line = tolower($0) }
		line ~ /^[[:space:]]*from[[:space:]]/ {
			in_stage = (line ~ ("[[:space:]]as[[:space:]]+" stage "[[:space:]]*$"))
		}
		in_stage { print }
	' "$2"
}

# True when USER part $1 is a literal non-root name or non-zero numeric ID.
is_unprivileged_id() {
	[ -n "$1" ] && [ "$1" != root ] && ! printf '%s\n' "$1" | grep -Eq '^0+$|[$]'
}

# Policy for the optional distroless `runtime` stage in the Dockerfile. Derived
# repositories that delete the stage are not checked. When the stage exists it
# must (1) build FROM the `RUNTIME_BASE_IMAGE` arg that `make build` fills with
# the digest lock, (2) keep that lock digest-pinned, (3) end as a non-root user
# and group, and (4) use an exec-form ENTRYPOINT, because distroless images have
# no shell. Its `runtime-build` stage must also build FROM the
# `RUNTIME_BUILD_IMAGE` arg, and the runtime stage may only copy from that
# stage, so the compiler image is digest-locked too.
# An empty lock is allowed: it means the selector was left blank, and
# `make build` refuses to build the runtime image without a pinned lock.
# Arguments: Dockerfile path, lockfile path (both default to the repository's).
check_runtime_image_policy() {
	runtime_dockerfile=${1:-Dockerfile}
	runtime_lockfile=${2:-config/lockfile.cfg}

	runtime_stage=$(print_dockerfile_stage runtime "${runtime_dockerfile}")
	[ -n "${runtime_stage}" ] || return 0

	runtime_from=$(printf '%s\n' "${runtime_stage}" | head -n 1)
	case "${runtime_from}" in
	*'${RUNTIME_BASE_IMAGE'[:}]*) ;;
	*)
		printf 'runtime stage in %s must build FROM ${RUNTIME_BASE_IMAGE...}\n' "${runtime_dockerfile}" >&2
		return 1
		;;
	esac

	# A missing or renamed `runtime-build` stage fails too, so the copy source
	# checked below is always the stage built from the locked compiler image.
	runtime_build_from=$(print_dockerfile_stage runtime-build "${runtime_dockerfile}" | head -n 1)
	case "${runtime_build_from}" in
	*'${RUNTIME_BUILD_IMAGE'[:}]*) ;;
	*)
		printf 'runtime-build stage in %s must build FROM ${RUNTIME_BUILD_IMAGE...}\n' "${runtime_dockerfile}" >&2
		return 1
		;;
	esac

	# The runtime stage may copy only from `runtime-build`, so the locked build
	# stage cannot be sidestepped by copying from another stage or an image.
	# Stage names are case-insensitive, so compare on lowercase.
	runtime_copy_sources=$(printf '%s\n' "${runtime_stage}" | awk '
		{ line = tolower($0) }
		line ~ /^[[:space:]]*(copy|add)[[:space:]]/ {
			while (match(line, /--from=[^[:space:]]*/)) {
				print substr(line, RSTART + 7, RLENGTH - 7)
				line = substr(line, RSTART + RLENGTH)
			}
		}
	')
	if [ -n "${runtime_copy_sources}" ] && printf '%s\n' "${runtime_copy_sources}" | grep -qv '^runtime-build$'; then
		printf 'runtime stage in %s may only COPY --from=runtime-build\n' "${runtime_dockerfile}" >&2
		return 1
	fi

	runtime_lock=$(sed -n "s/^DEV_DISTROLESS_STATIC_IMAGE_LOCK='\(.*\)'\$/\1/p" "${runtime_lockfile}")
	if [ -n "${runtime_lock}" ] && ! is_digest_pinned "${runtime_lock}"; then
		printf 'DEV_DISTROLESS_STATIC_IMAGE_LOCK must be pinned by digest in %s\n' "${runtime_lockfile}" >&2
		return 1
	fi

	# The last USER instruction wins in Docker, so judge that one. Only a literal
	# name or non-zero ID passes for the user and, when given, the group: root,
	# ID 0 (in any spelling), and variables that cannot be checked here are
	# rejected. `USER name` with no group keeps that user's own primary group.
	runtime_user=$(printf '%s\n' "${runtime_stage}" | sed -n 's/^[[:space:]]*[Uu][Ss][Ee][Rr][[:space:]]\{1,\}\([^[:space:]]*\).*/\1/p' | tail -n 1)
	runtime_group_ok=true
	case "${runtime_user}" in
	*:*) is_unprivileged_id "${runtime_user#*:}" || runtime_group_ok=false ;;
	esac
	if ! is_unprivileged_id "${runtime_user%%:*}" || [ "${runtime_group_ok}" = false ]; then
		printf 'runtime stage in %s must set a non-root USER and group\n' "${runtime_dockerfile}" >&2
		return 1
	fi

	runtime_entrypoint=$(printf '%s\n' "${runtime_stage}" | sed -n 's/^[[:space:]]*[Ee][Nn][Tt][Rr][Yy][Pp][Oo][Ii][Nn][Tt][[:space:]]\{1,\}//p' | tail -n 1)
	case "${runtime_entrypoint}" in
	'['*) ;;
	*)
		printf 'runtime stage in %s must use an exec-form ENTRYPOINT\n' "${runtime_dockerfile}" >&2
		return 1
		;;
	esac
}

# Print the last value a Dockerfile stage assigns to an ENV key, or nothing.
# Handles `ENV KEY=value` (also with several keys and quotes) and the legacy
# `ENV KEY value` form. Comment lines are ignored, and a later ENV overrides an
# earlier one, matching how Docker applies them.
print_dockerfile_stage_env() {
	print_dockerfile_stage "$1" "$2" | awk -v key="$3" '
		tolower($1) == "env" {
			if (NF == 3 && $2 == key) value = $3
			for (i = 2; i <= NF; i++) {
				if (index($i, key "=") == 1) value = substr($i, length(key) + 2)
			}
		}
		END { gsub(/["\047]/, "", value); print value }
	'
}

# The dev image must set GOTOOLCHAIN=local itself. The official golang images
# set it today, but stating it in the Dockerfile keeps `make build`/`make test`
# on the DEV_GO_IMAGE_LOCK toolchain even if the upstream default changes.
# Dockerfiles without a `dev` stage are skipped.
check_dev_image_policy() {
	dev_dockerfile=${1:-Dockerfile}

	[ -n "$(print_dockerfile_stage dev "${dev_dockerfile}")" ] || return 0
	if [ "$(print_dockerfile_stage_env dev "${dev_dockerfile}" GOTOOLCHAIN)" != local ]; then
		printf 'dev stage in %s must set ENV GOTOOLCHAIN=local\n' "${dev_dockerfile}" >&2
		return 1
	fi
}
