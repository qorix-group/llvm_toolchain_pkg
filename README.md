# llvm_toolchain_pkg

Trimmed LLVM release archives for the Bazel LLVM toolchains (`toolchains_llvm`) of Qorix repositories.

The official LLVM 19.1.1 Linux release is a 1.65 GB `.tar.xz` that extracts to 8.2 GB, and extracting it takes about 2.5 minutes on every fresh Bazel output base.
The trimmed archive keeps only what the toolchains use: the clang drivers, lld, the binary utilities, clang-tidy, clang-format, llvm-symbolizer, the coverage tools, clang's resource directory with the sanitizer runtimes, and the libc++ headers.
For 19.1.1 it is a 162 MB `.tar.zst` that extracts to about 1 GB in seconds.
The binaries are the LLVM project's own, repacked unchanged.

## Layout

| Path | Purpose |
| --- | --- |
| `versions/<llvm version>.toml` | One recipe per LLVM version: the upstream archive and its sha256, the revision, and the paths to keep. |
| `scripts/trim.py` | Builds the trimmed archive of one recipe. |
| `scripts/smoke_test.sh` | Checks an archive: every binary starts, C++ links with lld, ASan, UBSan and TSan report with symbolized frames, coverage reports, clang-tidy and clang-format work. |
| `licenses/LLVM-LICENSE.TXT` | LLVM's license, shipped in every archive as `LICENSE.TXT`. |
| `.github/workflows/build_release.yml` | Builds and tests every recipe on pull requests and publishes new revisions from `main`. |

## Releases

A release is named `llvm-<llvm version>-trim.<revision>` and carries the `.tar.zst` and its `.sha256`.
The archive's top-level directory has the release's name, which is the `strip_prefix` a consumer sets.
Each archive contains a `MANIFEST.json` with the upstream URL and sha256, the file list, and the system libraries the binaries load.

The workflow publishes a recipe from `main` when its release does not exist yet.
A published release never changes, because consumers pin its sha256.
The archive is reproducible: the same recipe and upstream archive always give the same uncompressed tar.
The compressed bytes can differ between zstd versions, so the published `.tar.zst` and its sha256 are the reference consumers pin.
For a recipe whose release exists, the workflow rebuilds it and fails if its contents differ from the published archive's, so a change to a recipe always needs a new revision.

## Adding a file to an archive

1. Add a glob pattern to `[keep] paths` in the recipe and bump `revision`.
2. Open a pull request; the workflow builds and smoke-tests the archive and attaches it to the run.
3. Merge; the workflow publishes the new revision.
4. Update the consumer's URL and sha256 to the new release.

Symlink targets and the shared libraries a kept binary loads from the distribution's `lib/` come along without being listed.
A pattern that matches nothing fails the build.
A new tool deserves a check in `scripts/smoke_test.sh` in the same pull request.

## Adding an LLVM version

1. Copy the newest recipe to `versions/<llvm version>.toml`.
2. Set `llvm_version`, the upstream `url`, `sha256` and `strip_prefix`, and `revision = 1`.
3. Adjust `keep` to the new layout, for example the version directory under `lib/clang/`.

The upstream sha256 of an LLVM release is listed in `toolchain/distributions/github.jsonc` of `toolchains_llvm`, and on the release page of `llvm/llvm-project`.

## Building locally

```bash
python3 scripts/trim.py versions/19.1.1.toml --out out
scripts/smoke_test.sh out/llvm-19.1.1-trim.3.tar.zst
```

The script needs Python 3.11 or later, `xz`, `zstd`, GNU `tar` and `readelf`, and about 12 GB of free disk.
`--upstream-file` takes an upstream archive already on disk, such as the copy in the Bazel repository cache, and checks it against the recipe's sha256.

## Access

The repository is private, so a download needs a GitHub token with read access to it.
Qorix CI uses the `SCORE_GITHUB_TOKEN` secret, the same token that downloads `qorix-group/qnx_sdp_pkg`.
The release asset ID for a download URL is listed by:

```bash
gh api repos/qorix-group/llvm_toolchain_pkg/releases/tags/llvm-19.1.1-trim.3 --jq '.assets[] | [.id, .name] | @tsv'
```
