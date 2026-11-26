# Source correspondence for published releases

## v1.6.3-local.2 (version 1.6.3, build 163.2)

- Upstream base: [lihaoyun6/AirBattery](https://github.com/lihaoyun6/AirBattery) commit
  `134e02f2861f933b862b2b6a9562a7f55e505e97`.
- Tag `v1.6.3-local.2` points to commit `27d898972a1439ec9783f43fdf09f92feeb6bd46`. Its tree has the same 313 files,
  contents and executable bits as `AirBattery-1.6.3-local.2-source.tar.gz`, the archive the binary was built from.
  All 312 entries of `SOURCE_MANIFEST.sha256` match.
- The binary was built from that archive before these changes were committed. The commits were made afterwards, so the
  manifest header says "uncommitted local modifications"; the commit history is not a record of how the work progressed.
- Libraries and tools under `AirBattery/libimobiledevice` are built from the archives in
  `AirBattery-1.6.3-local.2-third-party-source.tar.gz` by `scripts/build-helpers.sh`.

To check a checkout of the tag:

    git checkout v1.6.3-local.2
    grep -E '^[0-9a-f]{64} ' SOURCE_MANIFEST.sha256 | shasum -a 256 -c -

Commits after the tag change documentation only and are not the source of that binary: `README.md`, `README_zh.md`,
`release/RELEASE_NOTES.md` (updated to the wording shipped in the notarized download),
`release/WATCHBATTERY_PROVENANCE.md` and this file. The manifest check therefore reports the first three as different
on the branch head.

The git history inherited from upstream still contains upstream's earlier prebuilt helpers, including `comptest`. They
are not part of the tagged tree or of this release.
