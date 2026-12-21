# One-time setup for publishing and file uploads

These GitHub settings cannot be set from the code. `casperthygesen` is a personal account: no runner groups, the repository is the boundary.

## 1. Check the runners

```bash
flux get helmrelease -n arc-runners-system arc-runners-bootc-files
kubectl -n arc-runners-system get autoscalingrunnerset arc-github-runner-bootc-upload
kubectl -n arc-runners-system get vm bootc-iso-runner-vm
```

Then check that `arc-github-runner-bootc-upload` (the scale set) and `arc-github-runner-bootc-iso` (the VM's runner) are listed under **Settings > Actions > Runners**. If not, read the listener log
(`kubectl -n arc-systems logs -l actions.github.com/scale-set-name=arc-github-runner-bootc-upload`): `401` means a wrong App ID, installation ID or
key in `github-auth-bootc-files`; `404` means the App is not installed on this repository or lacks Administration: read and write.

## 2. Environments

**Settings > Environments > New environment**, once per row, no reviewers. For "main only" choose **Selected branches and tags** and
add the branch rule `main`. A reviewer would add a click but no protection: a PR that edits the workflow can drop the `environment:` line.

| Environment | Used by | Branches |
|---|---|---|
| `publish` | pushes to main, weekly rebuild | main only |
| `publish-pr` | PRs labelled `push`, `e2e`, `e2e-live` | any |
| `file-upload` | manual disk image upload, and the ISO `publish` job | main only |

## 3. Repository settings

- **Settings > Actions > General > Fork pull request workflows**: **Require approval for all outside collaborators** (the repo is
  public and your cluster runner takes its jobs).
- **Packages** > each package > **Manage Actions access**: only this repository has **Write**.

GitHub cannot protect `latest` and the release package tags. The `push` label (write access only) and the `main`-only `publish` environment guard
them. Keep write access to the repository to yourself.

## 4. First runs

- **PR image**: add the label `push`.
- **Disk image upload**: **Actions > Create disk image > Run workflow** on `main` (tag `latest`, variant `offline`, your public SSH key). The first run starts the runner pod (about a minute). The file is then at
  `https://shared-files.portableinfo.cloud/<name>` once you have published it on the admin page of the file server (the upload API writes private files only; the name is in the run summary).
- **ISOs**: every release builds both and uploads `github-runner-bootc-latest.iso` and `github-runner-offline-bootc-latest.iso` as private files, which replace the previous private copies; publish each on the admin page of the file server to replace the download. To run one by hand:
  **Actions > Create ISO > Run workflow** on `main` with the tag `latest` or a release tag (`latest-<runner version>-<date>-<n>`) and the variant.
  The build takes about 20 minutes. The file server should hold only those two files: delete any other ISO on its admin page.

| Symptom | Cause |
|---|---|
| `upload` (disk) or `Build and upload the ISO` waits for a runner | the scale set is not registered or the ISO runner VM is not running (step 1) |
| curl `401` | the pod started before the token existed: re-run |
| curl `422` | SHA-256 mismatch, truncated download: re-run |
| curl `507` / `413` | file server disk full, or over `MAX_FILE_BYTES` (8 GiB) |
| `publish` skipped on a PR | no `push`, `e2e` or `e2e-live` label |

## 5. App key rotation

The key is on every runner VM (`github-runner-seed-app`) and in the cluster Secret. Rotate both, then delete the old key.

## 6. Verify a release

```bash
gh attestation verify oci://ghcr.io/casperthygesen/github-runner-bootc@<digest> -R casperthygesen/github-runner-bootc \
  --signer-workflow casperthygesen/github-runner-bootc/.github/workflows/build.yaml --source-ref refs/heads/main
```
