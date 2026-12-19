# Steno workspace pilot

One WebSocket API serves one invite-only workspace of up to eight Macs. The pilot is experimental. Test with disposable identities and synthetic phrases before any sensitive conversation.

## What goes where

* Local Steno works without signing in. A configured pilot adds **Workspace**. Google sign-in uses the system browser, a random loopback port, state and PKCE. The relay verifies the Google ID token on connection. It binds the first approved device key to the account. There is no global search or lookup by email.
* An optimistic revision protects the roster, keys, display names, leases and current rooms. The [versioned document relay](relay/DOCUMENTS.md) adds a fixed audience and an encrypted projection per reader, including the recorder. A tagged reader can view the full history and receive live speech without activating a microphone. Ending capture ends live presence.
* Each pair compares a code over a separate trusted channel before sharing. The Mac derives directional per-phrase keys with X25519 and HKDF-SHA256 and seals text with ChaChaPoly. This design has no forward secrecy against later device-key compromise and has not been independently reviewed. The service sees identities, membership, traffic sizes and times. A compromised endpoint can see plaintext.
* API Gateway pushes to subscribed clients. Reconnect retrieves pages of current encrypted revisions. The server checks the numeric expiry before DynamoDB TTL cleanup. The document window defaults to 30 days from creation. The legacy mailbox separately deletes envelopes on receipt or after seven days. A disconnected client must sign in again. Unconfirmed changes can be lost.

## Compatibility

The app and Lambda are separate upgrades. A relay reporting `documents:1` can deliver versioned shares. The new Mac client falls back to full-inbox reads with an older versioned relay. Update the relay for scoped sync, bounded retry, owner removal with a version check and prompt removal notifications. Both clients need the updated app to see the new verification and recovery flow.

## Prepare

Use a dedicated non-root deployment identity with permissions scoped to these stacks and this function. The generated Lambda runtime role can only use the mailbox table and post to pilot WebSocket connections. Keep the AWS profile, downloaded desktop OAuth configuration, bootstrap code and local stores out of Git.

1. In a dedicated Google project configure the consent screen, select an external testing audience and create a **Desktop app** OAuth client. Only OpenID and profile are needed. Google documents the [basic sign-in exception](https://support.google.com/cloud/answer/15549945?hl=en) to the test user list. Steno checks workspace invitations separately. No Google service account or billing integration is needed by this code.
2. In the intended AWS account and us-west-2, deploy the foundation once. This allocates the on-demand table, route-free API and runtime role. It does not start a service or set up external logging.
3. Compile the isolated handler, run its tests, then install with the public desktop client ID. The installation uploads a zip directly to Lambda. It never writes to a bucket.

~~~sh
aws cloudformation deploy --region us-west-2 --stack-name steno-pilot \
  --template-file infra/pilot.yaml --capabilities CAPABILITY_IAM
cd infra/relay
cargo test --locked
cargo clippy --locked --all-targets -- -D warnings
nix shell nixpkgs#cargo-lambda nixpkgs#zig -c cargo lambda build \
  --release --target aarch64-unknown-linux-musl --locked --output-format zip
cd ../..
STENO_GOOGLE_CLIENT='<desktop-client-id>' ./infra/install.sh
~~~

The installer creates the function once. If route deployment fails after creation, review the stack events and deploy only the routes with the foundation's ApiId parameter. For subsequent code-only updates use Lambda update-function-code after testing. Changing the Google audience or runtime role requires a separate reviewed configuration update.

## Upgrade an initialized pilot

After the first installation, rebuild the ZIP as above. Keep a copy of the currently deployed ZIP in `infra/relay/target/.pilot-rollback/<lowercase SHA256 hex>.zip`. The upgrade script archives the candidate there for the next deployment. Use a deployment role scoped to the pilot with Lambda GetFunctionConfiguration, UpdateFunctionCode, InvokeFunction and DynamoDB DescribeTimeToLive. The probe expects an enrolled owner.

Use `./test-ui.sh --delivery-check` from the repository root to run three disposable clients against the Rust rehearsal. It simulates a missing receipt, a recorder restart, an offline reader, a socket replacement and a redaction racing an edit. No cloud login or microphone is required.

Run `python3 -B infra/test_upgrade.py` for isolated checks. With the intended profile, run `python3 infra/upgrade.py` for preflight. It compares the endpoint, OAuth client, table, TTL, runtime and rollback digest. A matching live version also gets a read-only probe. Run `python3 infra/upgrade.py --apply` in a quiet window to replace code using a revision precondition. An unsuccessful workspace probe triggers a rollback with another revision precondition. A transport error during upload or a conflicting deployment needs manual verification. Keep the old package and check the live digest before retrying. Never run the installation script over an existing function.

A passing probe confirms table access, schema compatibility and scoped sync support. Use the two-device check below for real sign-in, encrypted writes and reconnect.

## Local rehearsal

On an Apple silicon Mac, use these repository-root commands. They use disposable identities and stores. The workspace tests don't require a login, a running cloud stack, microphone access or a real transcript.

| Command | Coverage |
| --- | --- |
| `./test-ui.sh` | Native screens and a fast, in-memory relay rehearsal over pipes |
| `./tests/test-workspace.sh` | Three Mac clients over loopback WebSockets, Rust handler, AWS SDK transactions and a disposable DynamoDB emulator |
| `STENO_WIRE_BENCH=1 ./tests/test-workspace.sh --reuse` | Same test with a 60-phrase offline backlog, large rows, timing and frame-size checks |
| `target/ui/check --sync-bench` | Client-only timing for merging encrypted pages and constructing a long shared transcript |

The WebSocket test builds a fresh native test binary by default. Pass `--reuse` only after building the current sources with `./test-ui.sh` or the workspace script. The wrapper obtains websockets, Moto, boto3, PyJWT and cryptography via a temporary Nix shell if necessary. A disposable local identity provider drives the Mac loopback callback, cancellation, PKCE exchange and relay token validation. Only the test binaries use these endpoints. The production handler processes connections, document requests and callbacks. It tests lost receipts, late verification, duplicate and out-of-order frames, concurrent edits, owner confirmation on removal, reuse of a spent invite, gateway throttling and recovery after a connection drop. It also expires the recorder’s login during a share, reconnects a reader who missed an editor’s departure and simulates an unavailable local store during a redaction. The driver holds one gateway callback open until the other clients’ requests arrive, for both the live roster and a phrase. It checks payload markers in sent commands and persisted rows.

Use the two-device check for Google sign-in, deployed gateway limits and actual AWS permissions. The local emulator cannot certify those parts.

## Package a workspace pilot

From the repository root, run `./tools/package-mac.sh --pilot` on an Apple silicon Mac. The build reads `~/Library/Application Support/Steno Pilot/Pilot.json`, rejects unexpected fields and verifies the mounted image can load the bundled configuration. The separate `--pilot --distribute` path requires Developer ID and notarization credentials.

Send only `target/dist/Steno-Pilot-Slim-arm64.dmg` to the intended tester over a trusted channel. Compare its SHA-256 checksum separately. This build is ad hoc signed and requires macOS 15 or later on Apple silicon. It includes one workspace endpoint and both Google Desktop OAuth fields. Treat those fields as [recoverable by anyone with the image](https://developers.google.com/identity/protocols/oauth2/native-app). Use a dedicated installed-app client. Only an invitation or an existing approved device gives access to the workspace.

The recipient drags Steno into Applications, launches it, enters a fresh invitation and signs in. [Apple documents the first-launch prompt](https://support.apple.com/en-us/102445). Use a notarized build if local policy requires one.

## Two-device check

Use the same Pilot build on both Macs with two approved Google accounts. The default build has no bundled workspace. Sign in on the previously enrolled Mac if you already belong. A new invite is only for a new membership.

### First setup only

On a new deployment, the first owner uses the private code created by the installer. Quit Steno and run `open --stdin "$PWD/target/pilot-owner.code" target/Steno.app --args --setup-workspace` on the owner's trusted development Mac. Confirm **Owner invitation ready**, then sign in. Keep this file private.

A bundled `Pilot.json` takes priority. For an unbundled development build, use `STENO_PILOT_FILE` or the owner-only file at `~/Library/Application Support/Steno Pilot/Pilot.json`. Use the API identifier under `api` and the desktop OAuth fields `client_id` and `client_secret` under `installed`. Never distribute a personal token, refresh token or owner code.

### Existing pilot

1. **Connect.** An existing member chooses **Workspace → Sign in with Google** on their enrolled Mac. For a new member, choose **Copy invite** and send the link privately. The recipient opens it in Pilot or pastes it on the join screen and chooses **Join with Google**. Each invitation works once within 24 hours. A new link replaces the issuer's previous link. Removing the issuer invalidates their unused link. The first successful redemption binds the account and device.
2. **Check who can read.** Compare device codes through a trusted channel on both Macs. Stop if they differ. Each person should see the other in the directory. The app should never start a microphone on sign-in.
3. **Start privately.** Use ⌘N and Return on the recorder. Speak a short test phrase, for example “The sample is amber.” Wait until it appears. It should be absent on the reader. Type @ in the title, select the reader and confirm **Share full transcript**. The reader should see a live item under **My transcripts** and the earlier phrase when they open it. Only the recorder should have Stop.
4. **Catch up.** Disconnect the reader. Speak a different test phrase on the recorder, wait for it to appear and stop. Sign the reader back in. Check that both phrases appear once, in order, with no Live badge.
5. **Revise.** Correct one phrase and redact the other from the shared copy. Switch apps on the other Mac and return. Once synced, check both copies, ⌘K and a fresh text export. The removed phrase and superseded wording should be absent. Disconnect and check that access through a previously granted shared MCP link ends. A third uninvited account should have no access.

Use synthetic content. If a check fails, report the build, which Mac, which step and whether it recovered after reopening. Keep invite links, codes, tokens and transcript text out of diagnostics.

## Workspace list and identity

A pilot DMG includes one trusted relay profile. A single-profile pilot hides the workspace switcher. Developer builds can import a trusted configuration file in the same two-field JSON format. Use one distinct Google desktop client per deployment. Each workspace has an independent encrypted vault and device key. Only one connection can be active. Switching requires a fresh sign-in. An invite carries a relay ID and a one-time code. It cannot change the trusted endpoint or OAuth configuration. Never log invite URLs.

Google supplies a display name. The workspace scopes a stable member ID to the relay and the verified Google subject. Email addresses and self-claimed aliases play no role. The client can search an optional directory-supplied handle. This pilot distributes its small member roster to signed-in members and performs searches locally.

For a larger deployment, replace full roster broadcasts with authorized, rate-limited directory lookups scoped to the authenticated workspace. Return stable IDs, display names and directory-managed handles in bounded pages. Bind opaque cursors to the caller and query. Keep recent collaborators and groups available locally, cancel stale searches and recheck membership before admitting readers. Keep device verification separate from display names and handles. This larger service is future work.

## Limits and teardown

The ownership record, single active socket per user, bounded fan-out, 25 read/write unit limits and route throttles are intended for a small trial. These are not a spending cap. No optional CloudTrail trail, log group, dashboard or paid tracing is provisioned. Connections, requests and stored bytes can incur usage charges. Verify account and region before removal.

Delete the steno-pilot-routes stack and wait for deletion. Delete the steno-pilot Lambda function. Finally delete the steno-pilot foundation and wait for deletion. This permanently deletes pending mail, invitations and roster data. Local device copies survive. Revoke the Google OAuth client separately if retiring the workspace.

Before broader use, address token renewal, stale presence after prolonged outages, verified device replacement, large-library performance and audited key management. The local MCP helper can read an approved, temporary single-thread snapshot. It cannot browse pilot storage.
