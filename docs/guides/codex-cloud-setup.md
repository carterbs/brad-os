# Codex Cloud setup

Create a private environment for `carterbs/brad-os` in Settings → Codex Cloud → Environments. Give it no application secrets, Google identity or VPN. Keep network access restricted to the dependencies needed for setup. Never run `qa:start` in this environment. That command uses shared dev data.

## Install script

Use an Ubuntu x86-64 environment with network access during setup. This environment runs the backend against disposable Firestore and requires no Google credentials. Select Node 22 in the environment settings. Run the following commands in the environment setup phase from the checkout root. Network access is required for dependency downloads.

```bash
set -eu
node scripts/check-node-version.js
rustup toolchain install stable
rustup default stable
sudo apt-get update
sudo apt-get install -y openjdk-21-jre-headless curl
npm install --global firebase-tools@15.4.0
curl -fsSL https://github.com/gitleaks/gitleaks/releases/download/v8.24.3/gitleaks_8.24.3_linux_x64.tar.gz -o /tmp/gitleaks.tar.gz
echo "9991e0b2903da4c8f6122b5c3186448b927a5da4deef1fe45271c3793f4ee29c  /tmp/gitleaks.tar.gz" | sha256sum --check
mkdir -p /tmp/brad-gitleaks-setup
tar -xzf /tmp/gitleaks.tar.gz -C /tmp/brad-gitleaks-setup gitleaks
sudo install /tmp/brad-gitleaks-setup/gitleaks /usr/local/bin/gitleaks
gitleaks version
npm ci
cargo fetch --locked
firebase setup:emulators:firestore
```

Use a Node 22 installation with a writable global npm prefix, or install the CLI in a user-owned prefix and add its bin directory to PATH. Ensure the Java 21 runtime is selected by `java -version` and Rust stable is available in the task shell. Ubuntu versions without the Java 21 apt package can use a preinstalled Temurin 21 runtime.

## Start skill and acceptance

Use the following instructions in the environment start skill. Check the active checkout and stop on any missing prerequisite. No long-running service is required. Run the preflight from the checkout root to inspect the toolchain and see which checks are supported. It exits nonzero when a required tool is unavailable or Node is not version 22. It does not run the checks or access credentials.

```bash
cargo run --quiet -p dev-cli --bin brad-cloud-preflight
```

Run both commands below from the checkout root when verifying setup and before publishing. After publishing, start a fresh task and repeat the checks. Record the commit, test counts and emulator shutdown. Republish after changes to the lockfiles, runtime versions or Firebase CLI.

```bash
npm run validate
BRAD_IT_EMULATOR_PROJECT=demo-brad-os npm run test:integration:emulator
```

The integration runner starts and stops its own Firestore emulator and local API. Ports 8080 and 5001 must be free. The Firebase emulator download is cached under `~/.cache/firebase/emulators`; retain it in the environment cache if available. Do not configure production credentials or deploy from this environment. iOS builds, SwiftLint and simulator QA require macOS with Xcode and remain separate local checks. The GitHub Actions `cloud-emulator` job exercises the credential-free integration path on Ubuntu.
