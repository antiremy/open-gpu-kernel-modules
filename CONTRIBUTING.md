This repo is NVIDIA's open GPU kernel modules with P2P patches on top. It is run on its own, apart from NVIDIA and other P2P forks.

## Where changes go

- Fixes to the P2P patches, the `libcuda` patch, `install.sh` or the release tooling: open a pull request here.
- Bugs in NVIDIA's code that happen without the P2P patches: report them to
  [NVIDIA](https://github.com/NVIDIA/open-gpu-kernel-modules) instead.

## New driver releases

Each NVIDIA release gets its own `<version>-p2p` branch. The `New driver release` workflow and
`factory/` port the P2P commits onto each new release and open a pull request. The newest
tested branch is the default branch.

## Code style

Match the code around your change.
