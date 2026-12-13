# Error intake

Loopback service that turns signed error events from the owner's apps into one Slack alert per new or regressed problem and a read-only agent investigation in its thread. The contract is [docs/error-intake.md](docs/error-intake.md). It listens on `127.0.0.1:<port>` (default 8802) with `POST /errors` and `GET /health`, has no npm dependencies, and requires Node 22.13 or later for `node:sqlite`. Slack posting and gateway admission are voice intake's (`SlackPoster`, `gatewayCall`).

## Configuration

Read from `$ERROR_INTAKE_CONFIG`, else `$HUMANWARE_RUNTIME_ROOT/config/services/error-intake/config.json`; `config.example.json` shows every key.

- `apps.<name>`: `<name>` is the `app` field the sender puts in each event.
  - `agentId`: whose bot posts and whose turn is admitted. The bot token comes from `<AGENT>_SLACK_BOT_TOKEN`.
  - `slackChannel`: a registry entry in `config/channels/slack.json`.
  - `repo` and `guides`: where the investigation starts, copied into the request record.
  - `env.clientId` and `env.secret`: the environment variables the instance launcher fills through `ops/openclaw/runtime/secret-env-exec.sh` with the app's edge service-token client id and secret. The secret also keys the HMAC. An app without both, or without its bot token, is `unconfigured` and every event for it is refused.
  - `sources`: `investigate` or `alert` for each source the app sends. Any other source is refused.
- `port`, `dataDir` (default `$HUMANWARE_DATA_ROOT/working/projects/error-intake`), `rootsPerHour` (default 5), `quietDays` (default 7), `maxAttempts` (default 5), `maxBodyBytes` (default 16384), `toleranceSeconds` (default 300).

Environment: the variables above, `HUMANWARE_DATA_ROOT` (required), `HUMANWARE_RUNTIME_ROOT`, `ERROR_INTAKE_CONFIG`, and `OPENCLAW_BIN`.

## Data

`<dataDir>/errors.sqlite3` holds deliveries (replay keys), problems (allow-listed fields, counts, releases, state), and alerts (Slack thread, state, admitted run). `<dataDir>/requests/<digest>/request.json` is the record an investigation reads (0700 directories, 0600 files).

## Resolving

```sh
ERROR_INTAKE_DATA_DIR=<dataDir> node services/error-intake/resolve.mjs <app> <fingerprint>
```

The next occurrence opens a new root marked regressed. A problem quiet for seven days counts as resolved without this.

## Edge

The tunnel routes only the path `/errors` to the port, behind an access policy that admits each app's service token. Each app's token is its own include rule, never "any service token". The tunnel must forward the edge's signed assertion: the service reads the client id from its `common_name`.
