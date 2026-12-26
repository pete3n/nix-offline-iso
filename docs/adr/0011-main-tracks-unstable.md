# `main` tracks unstable; one release branch tracks stable

`main` moves from the current stable NixOS release to unstable, and a
`nixos-<release>` branch carries the current stable release, starting with
`nixos-26.11`. This supersedes the versioning section of ADR 0008, which kept
`main` on stable and refused to cut a release branch before a backport need
appeared. We want early warning when unstable breaks an installer, and a
stable line that such breakage cannot reach.

ADR 0008's main point still holds: every branch carries all five products.
Branches separate NixOS releases, never products.

## Rules

- Every change lands on `main` first. Fixes reach the release branch through
  `git cherry-pick -x`, so each backport names its source commit.
- A change goes straight to the release branch only when it makes no sense on
  unstable.
- The release branch takes fixes and lock updates, not features.
- We maintain one release branch. When NixOS ships a new release, we cut its
  branch from `main` and freeze the previous one.

## Pins

- `main` follows `nixos-unstable`; the release branch follows its own
  `nixos-<release>` channel. `nixpkgs-unstable` can advance without passing
  the NixOS installer tests, so we do not use it.
- The root lock and every example target lock pin the same nixpkgs commit and
  the same Determinate version. One command moves them together.
- We commit new pins only after every ISO builds and passes its VM test. `main`
  therefore holds the last known-good unstable, and can trail the channel.
- A scheduled job evaluates `main` against the newest unstable. It warns us
  and commits nothing.

## Considered options

- **Stable first, merged forward into `main`**: Git shows exactly which fixes
  `main` lacks, but the release pins and locks conflict on nearly every merge.
  Rejected.
- **One branch that builds both releases**: this needs no backports, but every
  script and Calamares patch must work on both releases, and every commit
  doubles the build matrix. Rejected.

## Consequences

- Backports bring back part of the copying cost that ADR 0008 removed. The
  limit of one maintained release branch bounds that cost.
- A plain clone builds unstable installers. Users who want stable must select
  the release branch.
- The first migration runs in order: freeze today's `main` as `nixos-26.05`,
  move `main` to 26.11 and pass its tests, cut `nixos-26.11`, then switch
  `main` to unstable. Breakage after the last step then comes from unstable.
