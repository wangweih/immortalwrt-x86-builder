#!/usr/bin/env bash
set -euo pipefail

fail() { printf '%s\n' "$*" >&2; exit 1; }

scripts=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
out=$(realpath -- "${1:?output directory required}")
cd "$out"
[[ $GITHUB_EVENT_NAME == 'schedule' || $GITHUB_EVENT_NAME == 'workflow_dispatch' ]] || fail "Unexpected release trigger."
[[ $GITHUB_REF == "refs/heads/$DEFAULT_BRANCH" ]] || fail "Releases require the default branch."
sha256sum --check SHA256SUMS || fail "The local release assets did not pass checksum verification."
version=$(cat build-version)
[[ $version =~ ^[0-9]{2}\.[0-9]{2}\.[0-9]+-[0-9a-f]{12}$ ]] || fail "Invalid build version."
tag="enhanced-$version"
expected_prefix="immortalwrt-$version-x86-64-generic-ext4-"
[[ -s "${expected_prefix}combined-efi.img.gz" && -s "${expected_prefix}combined.img.gz" ]]
grep -Fqx "Source revision: $GITHUB_SHA" build-source.txt || fail "Artifact commit differs from workflow commit."

# A stale upstream mirror must never move Latest back to an older stable version.
gh api --paginate "repos/$GITHUB_REPOSITORY/releases?per_page=100" \
    --jq '.[] | select(.draft == false and .prerelease == false) | .tag_name' |
    python3 "$scripts/release.py" check-version "${version%-*}"

existing=$(gh api --paginate "repos/$GITHUB_REPOSITORY/releases?per_page=100" \
    --jq ".[] | select(.tag_name == \"$tag\") | [.id, .draft] | @tsv")
if [[ -n $existing ]]; then
    read -r id draft <<<"$existing"
    if [[ $draft == false ]]; then
        echo "These build inputs have already been published ($tag)."
        exit 0
    fi
    # An interrupted upload can leave a draft. Its unverified assets are
    # replaced in the draft only, and the previous release stays available.
    gh release delete "$tag" --yes --repo "$GITHUB_REPOSITORY"
fi

gh release create "$tag" --draft --target "$GITHUB_SHA" --title "ImmortalWrt x86 增强版 $version" \
    --notes "根据 ImmortalWrt ${version%-*} 正式版构建。EFI 与 Legacy BIOS 镜像均为 ext4，系统分区 4 GiB。请先核对 SHA256SUMS，再按照 README 选择镜像。

升级前请单独备份数据。Docker、mwan3、Unbound、HTTPS DNS Proxy、AdGuard Home、nlbwmon、FileBrowser 和 OpenVPN 界面已移出预装。旧版请用本次发布的 upgrade-x86.sh 检查服务依赖，确认迁移方案后再升级。旧助手和 LuCI 直接刷写缺少这项检查。详见[升级说明](https://github.com/$GITHUB_REPOSITORY/blob/$GITHUB_SHA/README.md#升级和回退)。" \
    --repo "$GITHUB_REPOSITORY"

assets=( *.img.gz SHA256SUMS upgrade-x86.sh build-version build-source.txt build-lock.json packages.json firmware.manifest \
    feeds.buildinfo config.buildinfo istore-sources.json openclash-sources.json upstream-sha256sums upstream-sha256sums.sig )
gh release upload "$tag" "${assets[@]}" --repo "$GITHUB_REPOSITORY" || fail "Asset upload failed. Release remains a draft."
release_id=$(gh api "repos/$GITHUB_REPOSITORY/releases" --jq ".[] | select(.tag_name == \"$tag\" and .draft) | .id")
remote=$(gh api "repos/$GITHUB_REPOSITORY/releases/$release_id")
for asset in "${assets[@]}"; do
    local_digest=$(sha256sum "$asset" | cut -d' ' -f1)
    server_digest=$(jq -r --arg asset "$asset" '.assets[] | select(.name==$asset) | .digest' <<<"$remote")
    [[ "sha256:$local_digest" == "$server_digest" ]] || fail "GitHub digest mismatch for $asset. Release remains a draft."
done

gh release edit "$tag" --draft=false --latest --repo "$GITHUB_REPOSITORY"
gh release view "$tag" --repo "$GITHUB_REPOSITORY" --json url,isDraft,tagName
