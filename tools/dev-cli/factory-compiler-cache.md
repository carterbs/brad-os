# Measuring simulator builds and reusing compiler work

The factory builds the full BradOS Debug scheme for an Apple silicon simulator. Unseeded builds retain the existing three-job settings. Only a compiler-seeded build uses four jobs and omits the Intel simulator slice, debug symbols and IDE index. The SwiftLint plugin, ad hoc signatures, Watch app, services and requested QA still run. This configuration is specific to disposable factory QA and reduces source-level debugging information.

## Measure a cold build and an unchanged retry

Use a private, offline lab as described in [Private local VM activation](factory-service.md#private-local-vm-activation). Keep production disconnected. Build the broker test and both copies of factory-vm from the same revision. Set VM_LAB, VM_PROFILE, VM_ROOT and VM_WORK. The pool must have a pristine, unseeded template and no shared app bundles. Put the app revision in the index of a fresh VM_WORK and keep the journey, client and evidence untracked.

For the original measurement use commit `3c980b3b8c2ca8886b3a0c11e7a1fddc817470bf`, Xcode 26.5 (17F42), four vCPUs, 8 GiB RAM, iPhone 17 and iOS 26.5. Keep the machine otherwise idle and the kit, hardware and simulator fixed. With the new binaries installed in the disposable lab, run from the tooling checkout.

```sh
cp -n tools/dev-cli/tests/fixtures/KeychainJourney.swift "$VM_WORK/Journey.swift" &&
cmp tools/dev-cli/tests/fixtures/KeychainJourney.swift "$VM_WORK/Journey.swift" &&
VM_QUALIFY=1 VM_REPEAT=1 scripts/factory-worker-test cargo test --locked -p dev-cli --lib factory::vm::tests::sandbox_canary -- --ignored --nocapture
```

Each invocation reserves one new lease. Both requests run on separate clones under that lease. On an already qualified lab omit VM_QUALIFY. Keep the ordinary two-slot qualification checks before activation.

- Confirm two clean teardowns and matching source.txt files in proof and proof-retry. Verify the first line is tree `32cb378ce4a889ed74d5fcf3b81bda05f680394e` for the original app. Check the Keychain relaunch assertion and fresh capture in each.
- Read `App build elapsed_ms` in proof/journey.log. Require `Compiler seed available=false` on the unseeded image. Compare against 134,658 ms with a target of 67,329 ms or less. Repeat across multiple fresh leases and report all samples and the median. A seeded build or restore does not count toward the cold target.
- Verify the broker logs show `products=saved` then `products=restored`. The retry has no app build timer. Compare each request's elapsed_ms minus queue_ms to measure overall guest work including setup, testing and transfer. Keep the lease private.

## Optional compiler seed for different source trees

Use only an offline staging copy of the base, before running any worker. The operator must independently verify a reviewed protected integration or main commit and the matching kit. Never prime from a worker checkout, guest output or an uploaded archive. The digest below detects transfer errors. It does not establish provenance.

From the trusted repository, set SHA to the verified full commit ID and JOB to a fresh private directory. Mount JOB as job and the pinned kit as kit, both read-only.

```sh
git archive --format=tar.gz --mtime=2000-01-01T00:00:00Z "$SHA^{tree}" -- ios/BradOS packages/functions scripts/otel-collector package.json package-lock.json tsconfig.json > "$JOB/source.tar.gz" &&
shasum -a 256 "$JOB/source.tar.gz" | cut -d ' ' -f 1 > "$JOB/prime.sha256"
```

In the guest, as the same user that will run QA, execute the following command.

```sh
"/Volumes/My Shared Files/kit/factory-vm" --prime-compiler-cache
```

Discard the staging copy on any error. The command builds for the generic iOS simulator and moves only CompilationCache.noindex into ~/Library/BradOSCompilerSeed. It removes the temporary build tree on success. Inspect the image for leftover sensitive files, shut down and remove the provisioning shares. Keep the sparse cache on APFS. Seal the offline template, then requalify the changed pool before creating any trusted app seeds.

On each fresh clone, a matching tool, Xcode version and pins allow moving the local compiler cache into a new dd directory. Workers cannot write back to the template or to one another. On an app build failure with a seed, the guest sets the failed directory aside and tries a cold build once. A second failure propagates. A complete app restore skips this step. A separately requested hosted test may still compile its test host.

Run the lab check again, then use another fresh checkout with a known app edit. Confirm the edit appears and all tests pass. Inspect compiler diagnostic hits and misses in journey.log. A seed with zero reported hits proves no savings. Compare against an unseeded run with the same edit. Keep changes to the template offline and replace the seed when upgrading the kit. Revert to the pristine base and requalify to disable the seed.
