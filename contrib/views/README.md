# contrib/views

ID-mapped views of human-owned ZFS data for applications: the backing inodes keep their owner, inside a view they appear to
belong to the application's own identity. The deployment (one unit per declared view, the datasets, paths and ids) lives in the
deployment repository; this script is the logic it runs. It is moved here as it was and is a candidate for a rewrite into the
`czfs` binary, with the test below as the contract.

| File | Use |
|---|---|
| `office-view-mount.sh up DATASET SOURCE TARGET DISK_UID DISK_GID VIEW_UID VIEW_GID` | Proves DATASET is the ZFS dataset mounted at SOURCE (one `zfs mount -a` under a lock if not), binds SOURCE onto TARGET with the uid and gid mapped, and proves the mount is idmapped with the view's owner. TARGET exists only while the view is mounted. |
| `office-view-mount.sh down TARGET` | Unmounts the view and removes the empty mountpoint. |
| `office-view-mount.test.sh [SCRIPT]` | The behaviour against stub `zfs`, `findmnt`, `mountpoint`, `mount`, `umount` and `stat`. |

## Check

```sh
bash contrib/views/office-view-mount.test.sh
```
