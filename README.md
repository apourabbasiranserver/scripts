# scripts

Public mirror of [tsl3/scripts](https://git.greenweb.ir/tsl3/scripts).

## Synchronization

GitHub Actions synchronizes the upstream repository every 12 hours (00:00 and 12:00 UTC).

- Upstream branches are mirrored under `upstream/*` so this repository's default branch and workflow remain intact.
- Upstream tags are mirrored with their original names.
- Branches and tags removed upstream are pruned from the corresponding mirror refs.
- The workflow uses the automatically provided `GITHUB_TOKEN`; no personal access token or upstream credentials are stored.

To run a synchronization manually, open **Actions → Sync upstream repository → Run workflow**.
