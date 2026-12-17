# Factory merge

After Sol has reviewed and approved the exact PR head, run from the trusted
BradOS checkout with an authenticated GitHub CLI:

```sh
cargo run --manifest-path tools/dev-cli/Cargo.toml --bin factory-merge -- \
  --pr 123 --issue 456 --head <reviewed-full-lowercase-sha>
```

The PR must target integration and contain an exact `Refs #N` line.
The command checks that the head includes the current integration base, the live PR, linked issue, factory labels, current merge
state and successful CI jobs from the PR workflow. It squash merges with the
reviewed head as the expected commit and prints the resulting merge SHA.
It refuses stale or blocked PRs. The head argument records the caller's
review decision; the command does not perform or authenticate a review.
If the command reports an unconfirmed merge, inspect the PR before retrying.
