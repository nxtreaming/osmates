# shellcheck shell=bash
# The gated downloads answer 401 without a tester's token, so a release reads the bucket itself (ADR-0154).
# R2_FOLDER is the release's folder in the bucket, such as beta/, or empty for its root.

r2_ready() {
    local missing=() variable
    for variable in R2_ACCOUNT_ID R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY R2_BUCKET; do
        [[ -n "${!variable:-}" ]] || missing+=("$variable")
    done
    [[ ${#missing[@]} -eq 0 ]] || die "set ${missing[*]}: the R2 API token's values for the bucket"
    [[ -z "${R2_FOLDER:-}" || "$R2_FOLDER" =~ ^[a-z0-9-]+/$ ]] ||
        die "R2_FOLDER is $R2_FOLDER: a folder name ending in /, such as beta/, or empty"
    command -v aws >/dev/null || die "the bucket needs the AWS CLI: brew install awscli"
}

# R2 takes the checksums the S3 API requires, not the ones newer AWS CLIs add to every request.
s3api() {
    AWS_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID" AWS_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY" AWS_DEFAULT_REGION=auto \
        AWS_REQUEST_CHECKSUM_CALCULATION=when_required AWS_RESPONSE_CHECKSUM_VALIDATION=when_required \
        aws s3api "$1" --endpoint-url "https://$R2_ACCOUNT_ID.r2.cloudflarestorage.com" --bucket "$R2_BUCKET" "${@:2}"
}

# in_bucket <key> [<file>]: anything but a missing key stops.
in_bucket() {
    local key="$1" file="${2:-}" output status=0
    if [[ -n "$file" ]]; then
        output="$(s3api get-object --key "${R2_FOLDER:-}$key" "$file" 2>&1 >/dev/null)" || status=$?
    else
        output="$(s3api head-object --key "${R2_FOLDER:-}$key" 2>&1 >/dev/null)" || status=$?
    fi
    [[ $status -ne 0 ]] || return 0
    if grep -qE '\((404|NoSuchKey)\)' <<<"$output"; then
        return 1
    fi
    die "could not read ${R2_FOLDER:-}$key in $R2_BUCKET: $output"
}
