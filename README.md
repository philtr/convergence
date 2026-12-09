# Convergence

Convergence provides an authenticated sync API for offline-first apps and a separate room API.

## Local setup

1. Install the toolchain in `.tool-versions` and run `mix setup`.
2. Create a local PostgreSQL database, set `DATABASE_URL` to its connection URL, and run `mix ecto.migrate`.
3. Register an app and start the server.

```sh
mix run -e 'Convergence.Release.register_app("my-app", "My App")'
mix phx.server
```

Open [the local mail preview](http://localhost:4000/dev/mailbox) to read sign-in emails during development. Run `mix precommit` with a PostgreSQL server available. The test database defaults to `ecto://postgres:postgres@localhost/convergence_test`. Set `SYNC_TEST_DATABASE_URL` to use a different **disposable test database**. The test alias creates it and runs migrations.

## Deploy the sync API

Set `DATABASE_URL`, `RESEND_API_KEY`, and `SYNC_FROM` on the release. Use a sender address on a domain you have verified in Resend. Set `PHX_HOST`, `CHECK_ORIGINS`, and `SECRET_KEY_BASE` as required by the Phoenix release. Without `DATABASE_URL`, the room API can run by itself and the new sync API returns `404`.

```sh
bin/convergence eval 'Convergence.Release.migrate()'
bin/convergence eval 'Convergence.Release.register_app("my-app", "My App", "ABCDE12345", "com.example.myapp")'
```

For Apple App Attest, use the App ID prefix and bundle ID from the Apple Developer account. `SYNC_APP_ATTEST` applies to the new sync API.

| Value | Behavior |
| --- | --- |
| `off` (default) | Use email sign-in with bearer sessions. The public app ID identifies the app namespace. |
| `development` | Require Apple sandbox attestation. Use this with a separate development server and database. |
| `production` | Require Apple production attestation. Use this when your build uses Apple's production App Attest environment. |

When attestation is required, users must sign in with an attested installation. Before enabling it on a deployed app, verify sign-in, refresh, push, and pull on a physical iPhone using the exact ad hoc IPA and install method you intend to distribute.

If you registered an app without an Apple identity, attach it before enabling App Attest.

```sh
bin/convergence eval 'Convergence.Release.configure_apple_identity("my-app", "ABCDE12345", "com.example.myapp")'
```

## Mobile integration

See [the OpenAPI spec](openapi.json) for routes, payloads, and responses.

### Sign in

1. If App Attest is enabled, enroll the installation key as described below.
2. Send the registered `app_id` and the user's `email` to `POST /api/v1/auth/codes`. Keep the returned code request `id`.
3. Send `app_id`, `id`, and the eight-digit `code` to `POST /api/v1/auth/verify`. Save both returned session tokens in secure device storage.
4. Send `Authorization: Bearer <access_token>` on sync and sharing requests. Send `{"refresh_token":"…"}` to `POST /api/v1/auth/refresh` to renew the session. Run one refresh at a time and replace both saved tokens together. Send the current refresh token to `POST /api/v1/auth/revoke` when signing out online.

### Enroll and sign requests with App Attest

Request a challenge with `POST /api/v1/auth/challenges` and `{"app_id":"my-app"}`. Challenges are valid for five minutes and can be used once. For enrollment, Base64URL-decode the returned challenge and pass the SHA-256 digest of those bytes as `clientDataHash` to Apple's `attestKey`. Send `app_id`, `challenge`, `key_id`, and `attestation` to `POST /api/v1/auth/attest`. Use Base64URL without padding for the challenge, raw key identifier, and attestation object.

For each sign-in code request or verification, token refresh or revocation, and authorized sync or sharing call, get a fresh challenge. Form the following UTF-8 text by joining six lines with LF characters, with no trailing LF.

```text
v1
<challenge as received>
<HTTP method in uppercase>
<request path and raw query string, including '?' if a query is present>
<lowercase hex SHA-256 of the exact request body bytes>
<lowercase hex SHA-256 of the credential>
```

Use the empty byte string for an absent body. The credential is the access token for authenticated sync and sharing, the refresh token for refresh or revocation, the email code for code verification, and the empty string when requesting a code. Pass the SHA-256 digest of the six-line text to `generateAssertion`. Send the Base64URL values in `X-App-Attest-Key-ID`, `X-App-Attest-Challenge`, and `X-App-Attest-Assertion`. Serialize signed requests per key. On retry, sign a fresh challenge and keep the same mutation IDs.

### Sync and sharing

- Call `GET /api/v1/datasets` to find the account's private dataset and accessible entity datasets. Use the cursor you last applied to your local data when pulling. Start from zero for a new local copy.
- Create a shareable dataset by POSTing a client-generated UUID and a root object with `collection`, `record_id`, and `data` to `/api/v1/datasets`. Retry creation with the same UUID and original root object. Create the dataset on the server before pushing its attached records. A record stays in the dataset it was created in.
- Queue edits locally and push up to 50 at a time. Give each edit a mutation UUID. Use `expected_revision: null` on the first creation of a record. For updates and deletes, use the revision you last pulled or received from an applied mutation. Resolve conflicts in the app, then submit a new mutation UUID using the current revision.
- Pull changes on launch, reconnect, and periodically in the foreground. Apply each page and save its returned cursor in one local transaction. Continue while `has_more` is true. A deleted record has `deleted: true` and `data: null`.
- Owners invite people to individual entity datasets by email. Recipients sign in from the app, call `GET /api/v1/invitations`, and accept by POSTing `{}` to the invitation's acceptance endpoint. Viewers can pull, editors can also push, and owners manage access. An owner deletes an entity through the dataset endpoint. Each inviter can send up to 15 invitations per hour per app.
- Keep local records, cursors, and pending edits separate by app, user, and dataset. On account changes or loss of dataset access, clear the old synced copy and stop submitting its queued writes. Devices learn about access changes the next time they connect.

## Connect hosted Grok Bot

The mobile app creates tokens from a dataset's sharing screen. A dataset owner can give a named connector read and write access to that dataset. Deletion is a separate permission, off by default.

1. Use the mobile session to POST `{"name":"Grok Bot","expires_in_days":30,"allow_delete":false}` to `/api/v1/datasets/{dataset_id}/agent-tokens`. The supported expiry is 1 to 90 days and defaults to 30. Sign this request with App Attest when App Attest is enabled.
2. Show the returned `token` once. In Grok Bot, add a **Remote HTTPS** custom connector using the Convergence `/mcp` URL and the `Authorization: Bearer <token>` header. Keep the token out of prompts. The connector is available to bots on the same Grok account.
3. Use `GET /api/v1/datasets/{dataset_id}/agent-tokens` to show each token's name, expiry, permissions, last use, and revocation status. Use `DELETE /api/v1/datasets/{dataset_id}/agent-tokens/{token_id}` to revoke it. If the person who created a token loses ownership, the token loses access too.
4. Use `GET /api/v1/datasets/{dataset_id}/agent-tokens/{token_id}/audit` to show the connector's applied mutations, newest first. Follow `next_cursor` while `has_more` is true. Owners can review the log after revoking a token.

Grok calls `list_records`, `search_records`, `get_record`, and `put_record`. The token also enables `delete_record` if deletion was selected in the app. The server selects the dataset from the token. Record writes require a mutation UUID and an expected revision. Use a null expected revision to create a record. On a revision conflict, inspect the returned current record before retrying with a new mutation UUID. When retrying a request whose outcome is unknown, reuse its original mutation UUID and payload.

The MCP endpoint uses Streamable HTTP and requires the token for discovery and tool calls. List calls return up to 25 records per page, and each token can make up to 120 tool calls per minute. To keep the endpoint off the public internet, make it reachable through a private network that your hosted Grok Bot can join. [Grok Bot private networking](https://docs.grok.com/grok-bot/private-networks)

### Search dataset records

Use `search_records` to find current records. A `query` matches all search words across the record's text values, including nested text. Case is ignored. Omit `query` to browse. Search returns live records only.

```json
{
  "query": "garden plan",
  "collection": "tasks",
  "filters": {"status": "open"},
  "sort": {"field": "priority", "direction": "desc"},
  "limit": 10
}
```

- `collection` limits results to one collection. `filters` matches up to 10 top-level data fields by exact string, number, boolean, or null value. All filters must match, and a null filter matches an explicit null.
- A field sort defaults to ascending. Missing, null, object, and array values come last in either direction. Without a field sort, text searches rank by relevance and browsing starts with the newest revision. Ties use the newest revision first.
- Search returns `records`, `has_more`, and `next_offset`. Pass `next_offset` as `offset` with the same options for the next page. The default page size is 10 and the maximum is 25. Record edits between requests can shift results between pages.

### Publish a schema for agents

Keep a versioned manifest in the mobile app alongside its data model. During sync setup, a dataset owner can publish it with `PUT /api/v1/datasets/{dataset_id}/schema`. Use the same signed mobile session as for other dataset settings. The endpoint accepts the manifest directly and returns `{"manifest": ...}`. Use `GET` on the same path to read it. A dataset without a published schema returns `{"manifest":null}`.

```json
{
  "version": 1,
  "collections": {
    "tasks": {
      "description": "Tasks attached to this dataset.",
      "relationship": "Each task belongs to the dataset's root record.",
      "schema": {
        "type": "object",
        "required": ["title", "status"],
        "additionalProperties": false,
        "properties": {
          "title": {"type": "string", "description": "Short task name.", "minLength": 1},
          "status": {"type": "string", "enum": ["open", "done"]},
          "created_by": {"type": "string", "readOnly": true}
        }
      },
      "example": {"title": "Water the plants", "status": "open"}
    }
  }
}
```

Publish a higher integer version when the manifest changes. Resending the same version and contents is safe. An older version or different contents at the same version gets a `409 schema_version_conflict`. The manifest can contain up to 50 collections and 64 KiB of JSON. Use synthetic data for examples.

If your bundled manifest is older than the server's, leave the newer manifest in place. Fetch the current version after a publication conflict. Only introduce optional fields if older apps can ignore them on reads and preserve them on writes. A mobile put replaces the whole record, so an older client that drops unknown fields can erase them.

The validator supports a subset of JSON Schema. Use `type` with a single JSON type or an array of types, plus `properties`, `required`, boolean `additionalProperties`, `items`, `enum`, `minimum`, `maximum`, `minLength`, `maxLength`, `minItems`, `maxItems`, `title`, and `description`. Use `readOnly` on direct properties of the collection's root object. Unsupported keywords are rejected at publication. [JSON Schema validation keywords](https://json-schema.org/draft/2020-12/json-schema-validation)

Grok can call `describe_schema` with no arguments for the whole manifest or with `{"collection":"tasks"}` for one collection. After publication, agent puts must target a listed collection and pass validation. A `put_record` replaces the whole payload, so the agent must include any existing read-only fields with their original values. Agents cannot set those fields on new records. If a write fails validation, the tool returns `schema_validation_failed` with a JSON Pointer and a code. Mobile writes still use their existing validation rules. Agent delete permission still comes from the token.

### Require an update for a breaking change

Publish the new manifest with `minimum_client_schema_version` set to the oldest schema version that can safely sync. This value cannot exceed the published manifest version. The minimum stays in effect when a later manifest omits it and can only increase. Without a minimum, apps can sync as before.

Have each mobile app send its **bundled** schema version as `client_schema_version` in the pull query and as an integer in the push body. The dataset list includes `schema_version` for published manifests and `minimum_client_schema_version` when set. The app can use those fields to show an update prompt before attempting to sync.

If the app sends a version below the minimum or leaves it out, pull and push return HTTP `409` with:

```json
{
  "error": "schema_upgrade_required",
  "message": "Update this app to keep syncing this dataset.",
  "schema_version": 3,
  "minimum_client_schema_version": 3
}
```

Pause sync for that dataset, keep its cursor and pending edits, and prompt the user to update. After updating, migrate any local records and pending edits as needed before retrying. Set the reported version from the app's actual data model. Publishing a manifest does not migrate stored records or queued edits. Clients that predate this error will still be blocked and may show their generic sync error.
