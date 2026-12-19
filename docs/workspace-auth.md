# Workspace sign-in

Steno works locally without an account. A configured relay adds one workspace with a directory and encrypted transcript delivery. Today the only deployed sign-in path in this code is Google plus an invitation. A managed workplace could keep the transcript protocol and replace the way a Mac proves identity and joins the workspace.

## Three decisions

| Question | Current pilot | Proposed managed workspace |
| --- | --- | --- |
| Who is signing in? | The relay verifies a Google ID token. | The relay verifies a short-lived credential for this deployment, directly or through a trusted identity service. |
| Who can join? | The first member uses a setup code. Existing members can issue one-use invites that expire in 24 hours. | The organization decides eligibility. An eligible person enrolls on first sign-in. There are no invite links. Admin authority comes from policy. |
| Who can read a particular transcript? | The recorder selects verified recipients. The relay enforces the audience and each reader receives an encrypted copy. | Keep the same rules. Directory membership alone grants no transcript access. |

One person records. Readers can view a shared transcript without enabling their microphones. An agent still needs explicit approval on the Mac for a scoped, time-limited snapshot. See [agent access](agent.md) and the [document protocol](../infra/relay/DOCUMENTS.md).

## Walk the current implementation

1. **Select a trusted workspace.** [WorkspaceDirectory in mac/Workspaces.swift](../mac/Workspaces.swift) saves profiles and selects one at a time. Each has a distinct Google client ID. A link can select a known profile. It cannot direct the Mac to send a token to a new host. [PilotConfig in mac/PilotAuth.swift](../mac/PilotAuth.swift) derives an API Gateway URL in a fixed region and stage.
2. **Sign in on the Mac.** In the same file, `DesktopLogin` opens the browser, listens on an ephemeral loopback port and checks callback state. It uses the authorization code flow with PKCE and asks for `openid profile`. It exchanges the code for an ID token. A desktop client secret in a distributed app cannot serve as proof that a caller is the official app. See [Google's installed app flow](https://developers.google.com/identity/protocols/oauth2/native-app) and [OAuth for Native Apps](https://www.rfc-editor.org/rfc/rfc8252).
3. **Open the connection.** [connect and runSocket in mac/Pilot.swift](../mac/Pilot.swift) send the ID token in the Authorization header, the device public key in `X-Steno-Key`, and an optional `X-Steno-Invite`. Recovery can reuse a valid in-memory session. It does not silently redeem an invitation again. After expiry the user signs in again.
4. **Verify identity.** [Server::identify in infra/relay/src/main.rs](../infra/relay/src/main.rs) handles the WebSocket connection. It verifies the Google signing key, algorithm, issuer, audience and expiry and requires a subject. It derives the member ID from the API ID and subject. The resulting `Admission` also carries the client-supplied device key and optional code. Those inputs still need separate checks.
5. **Admit a member.** [Workspace::connect in infra/relay/src/model.rs](../infra/relay/src/model.rs) checks the code for first admission, enforces the member cap and binds one device key per account. A returning account must present the same key. A new socket displaces the old one. `Workspace::actor` checks the current socket and expiry when actions arrive. [API Gateway authorizes WebSockets at connection time](https://docs.aws.amazon.com/apigateway/latest/developerguide/apigateway-websocket-api-route-keys-connect-disconnect.html), so the relay must continue checking access.
6. **Authorize each document.** [documents.rs](../infra/relay/src/documents.rs) and [document_store.rs](../infra/relay/src/document_store.rs) enforce membership lifetimes, audiences and revisions. A new enrollment after removal must never regain access to the previous enrollment's documents. [PilotVault.swift](../mac/PilotVault.swift) and [SharedDocuments.swift](../mac/SharedDocuments.swift) handle local trust and protected content. Removing access cannot recall plaintext that someone already copied.

The pilot is sized for **eight enrolled Macs**. One versioned item holds the roster, connections and active rooms. `Workspace::view` sends the full member list to each member and filters rooms to their readers. The Mac can represent an optional handle. The current relay sends IDs, names and keys. There is no organization-wide directory query.

## What to standardize first

Keep the Mac, relay and deployment policy independent. One deployment selects one trusted identity provider and one admission policy. Start with a managed pilot at the existing size limit.

| Boundary | Proposed contract |
| --- | --- |
| Workspace profile | A stable workspace ID, trusted relay URL, expected credential audience and sign-in method. Keep the workspace ID stable across host changes. Only approved configuration can change where a credential goes. |
| Mac sign-in | Obtain a short-lived proof for that workspace, report expiry and support cancel, renew and sign-out. Use the system browser when supported. A deployment can supply a private adapter for a managed login service. |
| Relay identity verification | Validate the proof against server configuration. Return a verified issuer, stable subject, display name, optional handle and expiry. Keep the device key and any invitation outside those verified claims. Never trust a client-supplied identity header. |
| Admission | Use an invitation or verified organization eligibility. Enforce removal, credential expiry and entitlement changes on connected sessions as well as new ones. Give the organization an explicit way to deny re-enrollment. |
| Directory | Search only eligible people who have enrolled in this workspace. Return small pages with display names and optional handles. Resolve and verify the selected device before sharing. |

For a new deployment scope an identity by workspace, verified issuer and subject. Display names, handles and email addresses can change. [OpenID Connect defines the stable identity pair](https://openid.net/specs/openid-connect-core-1_0.html#ClaimStability). Preserve the existing pilot IDs and key namespaces during a transition. Never join two accounts just because their email addresses match.

Prefer a short-lived, [audience-restricted credential](https://www.rfc-editor.org/rfc/rfc9700#section-2.3) that the relay can verify. If a trusted gateway handles sign-in, document how the relay verifies the gateway, rejects untrusted headers and prevents clients from bypassing it. Keep organization-specific login code, endpoints, policy and credentials in the deployment environment.

Before expanding past the pilot, separate persistent members from active connections and transcript audiences. Replace full-roster broadcasts with bounded search and targeted updates. Raising the limit alone would send every member's details on every roster update.

## First change and test plan

1. Extract the current Google login and verification behind the two interfaces above. Preserve the existing member IDs, device checks, invitation behavior and document permissions.
2. Run a second, synthetic provider locally. Exercise automatic admission and denial without an invite. Reject wrong issuer, wrong audience, expired proof and a changed device key. Two issuers with the same subject must produce separate identities.
3. Check revocation with a live socket, reconnect after expiry and re-enrollment after removal. Verify that an eligible member outside a transcript's audience can neither read it nor edit it. Confirm that local recording still works when the identity service is offline.
4. Audit the profile parser and screen copy in [PilotView.swift](../mac/PilotView.swift), [PilotAuth.swift](../mac/PilotAuth.swift) and [Workspaces.swift](../mac/Workspaces.swift). Update [packaging](../tools/pilot_config.py), [installation](../infra/install.sh), [gateway routes](../infra/routes.yaml) and [upgrade validation](../infra/upgrade.py) for the selected mode.

The current regression harness runs with synthetic identities and local services. It exercises the existing Google-shaped flow. The proposed managed provider and tests above are future work.

```sh
(cd infra/relay && cargo test --locked --all-targets)
bash tests/test-workspace.sh
```

See [workspace setup](../infra/README.md), [the local identity fixture](../tests/workspace_identity.py) and [the WebSocket exercise](../tests/workspace_wire.py). No deployment or real sign-in is needed to inspect these paths.

## Brief for an internal reviewer

> Read the current Mac and relay sign-in paths above. Find the approved way for a native Mac app to obtain a short-lived credential for a specific relay. Identify who validates it, the stable identity fields, the source of eligibility and handles, and what happens when someone loses access during a connection. Check whether the approved gateway supports WebSocket upgrades. Compare direct verification with a private adapter and recommend the smallest viable change. Separate portable interfaces and synthetic tests from private deployment instructions. Keep internal details in the internal review and use no real credentials or transcripts.
