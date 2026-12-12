#!/usr/bin/env bash
# office-view-mount: project a human-owned ZFS dataset to one application through an ID-mapped bind mount. The backing inodes
# keep their owner; inside the view they appear to belong to the application's own identity.
#   office-view-mount up DATASET SOURCE TARGET DISK_UID DISK_GID VIEW_UID VIEW_GID
#       make sure DATASET is the ZFS dataset mounted at SOURCE (one `zfs mount -a` under a lock if it is not), then bind SOURCE
#       onto TARGET with DISK_UID -> VIEW_UID and DISK_GID -> VIEW_GID mapped, and prove the mount is idmapped with the view's
#       owner. Already up and right: nothing to do. TARGET exists only while the view is mounted on it.
#   office-view-mount down TARGET
#       unmount TARGET and remove the empty mountpoint.
# Commands used from PATH: zfs, findmnt, mountpoint, mount, umount, flock, stat, install, grep, rmdir.
set -euo pipefail

source_is_expected_dataset() {
  [[ "$(findmnt --raw --noheadings --first-only --output SOURCE --mountpoint "$source" 2>/dev/null || true)" == "$dataset" ]] \
    && [[ "$(findmnt --raw --noheadings --first-only --output FSTYPE --mountpoint "$source" 2>/dev/null || true)" == "zfs" ]]
}

action="${1:-}"
case "$action" in
  up)
    [[ "$#" -eq 8 ]] || { echo "usage: $0 up DATASET SOURCE TARGET DISK_UID DISK_GID VIEW_UID VIEW_GID" >&2; exit 2; }
    dataset=$2
    source=$3
    target=$4
    disk_uid=$5
    disk_gid=$6
    view_uid=$7
    view_gid=$8

    # NixOS's zfs-mount.service is a RemainAfterExit `zfs mount -a` pass. During a switch,
    # systemd can deactivate mountinfo-derived ZFS .mount units while zfs-mount.service
    # itself remains active, so After=/Requires= alone can expose a transiently absent source.
    # Converge that exact readiness condition here. One caller runs the canonical mount-all
    # operation while the lock keeps concurrently starting office views from racing it.
    if ! source_is_expected_dataset; then
      install -d -m0755 /run/nixstorage
      exec {zfs_lock}>/run/nixstorage/zfs-mount.lock
      flock --exclusive "$zfs_lock"
      if ! source_is_expected_dataset; then
        zfs mount -a
      fi
      flock --unlock "$zfs_lock"
    fi

    source_is_expected_dataset \
      || { echo "office view source is not the expected mounted ZFS dataset: $dataset at $source" >&2; exit 1; }
    [[ "$(zfs get -H -o value mounted "$dataset")" == "yes" ]] \
      || { echo "office view dataset reports itself unmounted: $dataset" >&2; exit 1; }
    [[ "$(zfs get -H -o value mountpoint "$dataset")" == "$source" ]] \
      || { echo "office view dataset has the wrong mountpoint: $dataset (expected $source)" >&2; exit 1; }
    # The mountpoint exists ONLY while the idmapped view is mounted on it. A leftover empty directory would satisfy
    # a hostPath of type Directory and hand a pod an empty, unmapped tree on tmpfs instead of failing it (found in use:
    # two mountpoints stayed behind, empty, after their views left). So the directory is created
    # right before the mount and removed again whenever this script ends without the view mounted on it.
    view_up=0
    cleanup_target() {
      if [[ "$view_up" -ne 1 ]] && ! mountpoint --quiet "$target"; then
        rmdir "$target" 2>/dev/null || true
      fi
    }
    trap cleanup_target EXIT
    install -d -m0755 "$target"

    if mountpoint --quiet "$target"; then
      findmnt --noheadings --output VFS-OPTIONS --target "$target" \
        | grep --quiet --word-regexp idmapped \
        || { echo "office view target is mounted but not idmapped: $target" >&2; exit 1; }
      [[ "$(stat --format '%u:%g' "$target")" == "$view_uid:$view_gid" ]] \
        || { echo "office view exposes the wrong owner: $target" >&2; exit 1; }
      view_up=1
      exit 0
    fi

    # util-linux builds a user namespace whose first ID is the backing-filesystem ID and
    # whose second ID is the ID exposed by the mount. Proven in use: 1000:33 makes
    # an inode owned by uid 1000 appear as www-data and an app-created file land on disk as 1000.
    mount --bind \
      --map-users "$disk_uid:$view_uid:1" \
      --map-groups "$disk_gid:$view_gid:1" \
      "$source" "$target"

    findmnt --noheadings --output VFS-OPTIONS --target "$target" \
      | grep --quiet --word-regexp idmapped \
      || { echo "office view mount did not acquire the idmapped flag: $target" >&2; exit 1; }
    [[ "$(stat --format '%u:%g' "$target")" == "$view_uid:$view_gid" ]] \
      || { echo "office view exposes the wrong owner: $target" >&2; exit 1; }
    view_up=1
    ;;
  down)
    [[ "$#" -eq 2 ]] || { echo "usage: $0 down TARGET" >&2; exit 2; }
    target=$2
    if mountpoint --quiet "$target"; then
      umount "$target"
    fi
    # no empty mountpoint may outlive the view (see up)
    if ! mountpoint --quiet "$target"; then
      rmdir "$target" 2>/dev/null || true
    fi
    ;;
  *)
    echo "usage: $0 <up|down> ..." >&2
    exit 2
    ;;
esac
