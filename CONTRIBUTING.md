# Contributing

Thank you for your interest in contributing! Start by
reading the [development conventions]. Submissions that
do not follow the conventions will be rejected.

[development conventions]:
https://github.com/praxis-proxy/conventions/blob/main/docs/conventions.md

## Getting Started

1. Fork the repository, clone your fork and create a branch.
2. Choose a demo from the [demo index]. Each demo has its own prerequisites
   and run instructions in `demos/<name>/README.md`.
3. Run the affected demo and its checks locally. Compare the result with
   the behavior described in its README and report what you verified in
   your pull request.

For example, run these [CI checks] for the [Grid GLB demo] from the repository
root. They check shell syntax and the presence of the Forge configuration
without starting any clusters. Follow the demo's README to verify routing.

```console
bash -n scripts/run-grid-demo.sh
bash -n demos/grid-glb-demo/run.sh
test -f demos/grid-glb-demo/forge.yaml
```

For a new demo, put the scripts and configuration in `demos/<name>/`. Include
a README with setup steps, expected results and any cleanup instructions.
Add the demo to the [demo index] and follow the [media guidelines].

[demo index]: README.md
[Grid GLB demo]: demos/grid-glb-demo/README.md
[CI checks]: .github/workflows/demo-contract.yaml
[media guidelines]: README.md#media-and-large-files

## Picking Up an Issue

Look for an unassigned [issue] with a milestone, a project board and
`Medium` or `Low` priority. Maintainers assign `Urgent` and `High` work.
If triage is incomplete or the priority is unclear, ask a maintainer.

Check the discussion and open pull requests for work already underway.
If the issue is available, comment with your plan and assign yourself.
If you lack permission, ask a maintainer to assign you. The [triage workflow]
updates labels only.

[issue]: https://github.com/praxis-proxy/demos/issues
[triage workflow]: .github/workflows/issue-triage.yaml

## Larger Changes

Start with an [issue] describing what you want to change and why. Wait for
maintainers to accept it before implementing the change. If they add
`triage/needs-proposal`, follow the [proposal process] first.

[proposal process]:
https://github.com/praxis-proxy/enhancements/blob/main/docs/process.md

## Pull Request Guidelines

Follow the shared [PR conventions] when preparing a pull request.

- At most 750 added lines of production code, subject to the shared exclusions
- A `Signed-off-by` trailer on every commit (`git commit -s`)
- Cryptographically signed commits (GPG or SSH)
- Human authorship: commits authored or signed-off by tools are rejected
- Conventional commit subjects (`type(scope): summary`, ≤72 chars)

[PR conventions]:
https://github.com/praxis-proxy/conventions/blob/main/docs/conventions.md#pull-request-conventions
