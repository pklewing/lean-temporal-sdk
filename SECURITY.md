# Security policy

## Supported versions

lean-temporal-sdk is a prototype before 1.0. Only the latest release and
`main` receive fixes.

## Reporting a vulnerability

Please do not open a public issue for a security problem. Report it
privately through GitHub's private vulnerability reporting: on the
repository's **Security** tab, choose **Report a vulnerability**
([direct link](https://github.com/pklewing/lean-temporal-sdk/security/advisories/new)).

Include what is affected (the Lean library, the Rust bridge in `bridge/`, a
script or the CI), how to reproduce it, and the impact you expect. You will
get an answer within a week. Once a fix is released, the advisory is
published with credit to you unless you prefer otherwise.

A problem in Temporal Core, the Temporal server or another SDK belongs to
the [Temporal project](https://github.com/temporalio); a problem in Lean
belongs to the [Lean project](https://github.com/leanprover/lean4).
