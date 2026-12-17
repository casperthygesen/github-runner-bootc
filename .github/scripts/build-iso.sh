#!/usr/bin/env bash
# Builds the installer ISO of a published image into ./out/bootiso/install.iso with bootc-image-builder, on the cluster runner (create-iso.yaml).
# Needs IMAGE_FULL, TAG and BIB_IMAGE.
set -euo pipefail

# only a published release becomes the latest ISO: `latest` or a release tag
[[ "$TAG" == latest || "$TAG" =~ ^latest-[0-9]+\.[0-9]+\.[0-9]+-[0-9]{8}-[0-9]+$ ]] || { echo "::error::tag must be latest or a release tag (latest-<runner version>-<date>-<n>)"; exit 1; }
mkdir -p out
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
gib() { sudo du -sk "$@" 2>/dev/null | awk '{ s += $1 } END { printf "%.1f", s / 1048576 }'; }

# bootc-image-builder's osbuild store (the downloaded installer RPMs and stage results) and RPM metadata live on the
# runner's persistent volume (/var/cache/bib, see the scale set in talos-gitops), so most of the ~970 RPMs are not
# downloaded on every build. Without that volume this is just a scratch directory. Wipe it past 25 GiB.
cache=/var/cache/bib
sudo mkdir -p "$cache/store" "$cache/rpmmd"
echo "bib cache before: $(gib "$cache") GiB (downloaded RPMs $(gib "$cache/store/sources") GiB)" | tee -a "$summary"
if [[ "$(sudo du -sk "$cache" | cut -f1)" -gt $((25 * 1024 * 1024)) ]]; then
  echo "bib cache over 25 GiB: wiping it" | tee -a "$summary"
  sudo rm -rf "${cache:?}/store" "${cache:?}/rpmmd"
  sudo mkdir -p "$cache/store" "$cache/rpmmd"
fi

sudo podman pull -q "$IMAGE_FULL:$TAG"
sudo podman pull -q "$BIB_IMAGE"
bash .github/scripts/disk-report.sh "pull images"

# /host-dev is the node's live /dev (see the scale set): osbuild needs the loop devices it creates
args=(--type iso --rootfs xfs --config /config.toml --local "$IMAGE_FULL:$TAG")
run=(sudo podman run --rm --privileged --pull=never --security-opt label=type:unconfined_t
  -v /var/lib/containers/storage:/var/lib/containers/storage -v /host-dev:/dev -v /run/udev:/run/udev:ro
  -v "$PWD/iso.toml:/config.toml:ro" -v "$PWD/out:/output"
  -v "$cache/store:/store" -v "$cache/rpmmd:/rpmmd")
if [[ "${ISO_CHECKPOINTS:-}" == 1 ]]; then
  # a volume mounted with :U chowns the cached trees to the runner user, and osbuild then cannot copy them into the FAT boot image
  if sudo find "$cache/store/objects" -mindepth 1 -maxdepth 1 ! -user root 2>/dev/null | grep -q . ; then
    echo "cached osbuild trees are not owned by root: wiping them" | tee -a "$summary"
    sudo rm -rf "${cache:?}/store/objects"
  fi
  # bootc-image-builder cannot checkpoint: it renders the manifest, then osbuild runs here with the pipelines whose input does not
  # change between releases (build, efiboot-tree, anaconda-tree) kept in the store, so a later build skips them
  "${run[@]}" --entrypoint sh "$BIB_IMAGE" -ec '
    bootc-image-builder manifest "$@" > /tmp/manifest.json
    exec osbuild --store /store --output-directory /output --cache-max-size=20GiB --export bootiso \
      --checkpoint build --checkpoint efiboot-tree --checkpoint anaconda-tree - < /tmp/manifest.json' sh "${args[@]}" 2>&1
else
  "${run[@]}" "$BIB_IMAGE" "${args[@]}" 2>&1
fi \
  | while IFS= read -r line; do
    printf '%s\n' "$line"
    # a row at the start of every osbuild pipeline: the writes since the previous row are those of the previous pipeline
    if [[ "$line" == "Pipeline "*:* ]]; then bash .github/scripts/disk-report.sh "start of ${line%%:*}"; fi
  done
bash .github/scripts/disk-report.sh "bootc-image-builder"
sudo chown -R "$(id -u):$(id -g)" out

# the container storage is persistent too: drop the layers of the previous image, and the images of older releases of this variant (every
# release has its own tag; the next release shares most layers with this one, so this one stays)
images() { sudo podman images --format '{{.Repository}}:{{.Tag}} {{.Size}}' | grep -E 'github-runner-bootc|bootc-image-builder' || true; }
echo "images before the cleanup: $(images | wc -l)" | tee -a "$summary"
images
sudo podman image prune -f >/dev/null
sudo podman images --format '{{.Repository}}:{{.Tag}}' "$IMAGE_FULL" | grep -vxF "$IMAGE_FULL:$TAG" | xargs -r sudo podman rmi >/dev/null 2>&1 || true
echo "images after the cleanup: $(images | wc -l)" | tee -a "$summary"
images

echo "bib cache after: $(gib "$cache") GiB (downloaded RPMs $(gib "$cache/store/sources") GiB)" | tee -a "$summary"
ls -l out/bootiso/install.iso
{
  echo "ISO is $(( $(stat -c %s out/bootiso/install.iso) / 1048576 )) MiB"
  echo
  echo "SHA-256: \`$(sha256sum out/bootiso/install.iso | cut -d' ' -f1)\`"
} >> "$summary"
