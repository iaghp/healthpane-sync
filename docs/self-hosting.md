# Hosting your own relay

HealthPane syncs straight from your iPhone to your Mac when they're on the same network. A relay lets them sync when they aren't: the iPhone leaves encrypted batches on it and your Mac collects them later. Everything on the relay is encrypted on the phone, and the relay never has the key.

The relay is a single small program with one SQLite file. Run it one of three ways:

- **On a server with Caddy** (below): a small Linux server with Docker and a domain name pointing at it. Any cheap VPS is plenty.
- **Behind a Cloudflare Tunnel** ([further down](#cloudflare-tunnel)): any machine with Docker, even a computer at home, with no open ports. Your domain has to use Cloudflare for its DNS.
- **On Cloudflare Workers** ([further down](#cloudflare-workers)): no machine and no domain of your own. A second implementation of the same relay, in `RelayWorker/`, that Cloudflare runs for you; its free plan is enough for a household.

For the first two, put it on a machine that stays on. The relay's job is to hold batches while your Mac is asleep or away; a relay on the Mac itself only helps while that Mac is on.

## Start it

1. Clone this repository on the server and go into `Relay/`.
2. Create a file named `.env` there:

   ```sh
   RELAY_DOMAIN=relay.example.com
   RELAY_SETUP_TOKEN=paste-a-random-secret-here
   ```

   Make the setup token with `openssl rand -base64 32`.

3. Run `docker compose up -d`.

[Caddy](https://caddyserver.com) sits in front of the relay and gets an HTTPS certificate for your domain automatically, so ports 80 and 443 must be open. Check it's up with `curl https://relay.example.com/v1/health`, which answers `ok`.

## Cloudflare Tunnel

A [Cloudflare Tunnel](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/) connects the relay out to Cloudflare, which serves it at your domain over HTTPS. Nothing on your network needs to accept incoming connections. The free plan is enough.

1. In the Cloudflare dashboard, go to **Zero Trust › Networks › Tunnels** and create a tunnel. Choose **Docker** as the environment and copy the token from the command it shows (the long value after `--token`).
2. Add a **public hostname** to the tunnel, such as `relay.example.com`, with service type **HTTP** and URL `relay:8080`. That is the relay container's name and port inside the compose file.
3. On the machine that will run it, clone this repository, go into `Relay/`, and create `.env`:

   ```sh
   RELAY_SETUP_TOKEN=paste-a-random-secret-here
   TUNNEL_TOKEN=paste-the-tunnel-token-here
   ```

   Make the setup token with `openssl rand -base64 32`. `.env` is ignored by git and left out of the Docker build (`.dockerignore`), so neither value reaches the repository or the image; compose reads it only to start the containers.

4. Run `docker compose -f compose.cloudflare.yaml up -d`, and check it with `curl https://relay.example.com/v1/health`, which answers `ok`.

Then connect your devices as below, with `https://relay.example.com`.

Cloudflare's quick tunnels (`cloudflared tunnel --url …`, on a `trycloudflare.com` address) aren't suitable: their address changes each time they start, and the iPhone learns the relay's address once, when it pairs.

Cloudflare ends the HTTPS connection at its edge, so it can see what the relay sees: the envelopes' unencrypted headers, sizes and timing, and the devices' relay tokens. It can't read Health data, which stays sealed end to end. See [security.md](security.md).

## Cloudflare Workers

`RelayWorker/` is the same relay written for [Cloudflare Workers](https://developers.cloudflare.com/workers/): the same API ([relay.md](relay.md#the-relay-on-cloudflare-workers)), checked with the same client tests. Cloudflare runs it and keeps its data, so there is nothing to keep on, patch or back up, and it gets an HTTPS address on `workers.dev` without a domain. You need a free Cloudflare account and Node.js on the computer you deploy from.

1. In `RelayWorker/`, install the tools:

   ```sh
   npm install
   ```

2. Sign in to Cloudflare. This opens a browser:

   ```sh
   npx wrangler login
   ```

3. Deploy. It prints the relay's address, such as `https://healthpane-relay.your-name.workers.dev`:

   ```sh
   npx wrangler deploy
   ```

4. Give it a setup token. Make one with `openssl rand -base64 32` and paste it when asked. Until this is done nobody can sign up, so the order is safe, and a token shorter than 16 characters lets nobody sign up either:

   ```sh
   npx wrangler secret put SETUP_TOKEN
   ```

5. Check it with `curl https://healthpane-relay.your-name.workers.dev/v1/health`, which answers `ok`. Then connect your devices as below.

What differs from the relay in `Relay/`:

- **It holds at most 20 MB for a dataset** (`MAX_DATASET_BYTES` in `wrangler.jsonc`), about one to four months of ordinary days. Past that it refuses uploads, the iPhone keeps what was refused and sends it again later, and nothing is lost. A whole history doesn't fit: send that over the local network or an address ([direct-link.md](direct-link.md)).
- **It keeps envelopes 30 days** (`RETENTION_DAYS`), not 90. A Mac counts as away after 14 (`ABSENCE_DAYS`), as on the other relay.
- **It wakes the iPhone only with an Apple push key**, set as below. Without one, the Mac's "Wake iPhone" through the relay says the relay has no Apple push key.
- **Cloudflare is the relay's operator.** It runs the code and stores the sealed envelopes, so it sees what any relay sees: headers, sizes and timing, addresses, and the devices' relay tokens. It can't read Health data. See [security.md](security.md#what-an-outsider-can-see).

Cloudflare's free plan allows 100,000 requests a day and 5 GB of storage. A Mac with the app open asks when it launches, wakes or comes to the front, then once a minute while data is arriving and less and less often while nothing is, down to every 15 minutes: a few hundred requests a day.

<a id="waking-the-iphone-from-cloudflare-workers"></a>**Waking the iPhone from it** (optional) needs the same Apple push key as the other relay: make it as in step 1 of [Waking the iPhone](#waking-the-iphone-optional). Then, in `RelayWorker/`, give the relay the key file's contents and the three values that go with it. Each is stored encrypted by Cloudflare, and the key never goes into the repository:

```sh
npx wrangler secret put APNS_KEY < ~/Downloads/AuthKey_ABC123DEFG.p8
npx wrangler secret put APNS_KEY_ID      # the Key ID shown with the key
npx wrangler secret put APNS_TEAM_ID     # your Apple Developer Team ID
npx wrangler secret put APNS_TOPIC       # the iPhone app's bundle ID
```

All four turn waking on; with any missing the relay answers as one without a key. Why Apple turned a push down is in the relay's log (`npx wrangler tail`), by device ID, never by push token. Remove the key with `npx wrangler secret delete APNS_KEY`.

To try it on your own computer first, put `SETUP_TOKEN=` and a token in `RelayWorker/.dev.vars`, run `npx wrangler dev`, and use `http://127.0.0.1:8787`. Run its tests with `npm test` and its type check with `npm run check`; neither needs that file.

## Connect your devices

In the Mac app's settings, enter `https://relay.example.com` and the setup token. Then pair (or pair again) your iPhone: the QR code carries the relay's address, and the phone gets its own token during pairing, so you never type anything on the phone. From then on the phone sends straight to the Mac when it can, and to the relay when it can't, and the Mac collects from the relay when it launches, wakes or comes to the front, and every one to 15 minutes in between.

## Waking the iPhone (optional)

The iPhone app only runs now and then in the background, when iOS lets it. With an Apple push key, the relay can send the phone a silent push when your Mac asks, so it syncs sooner. The push says only "sync now" and carries no Health data. Without a key, everything else works the same.

The key must come from the Apple Developer team that signs your iPhone app, so this works when you build the app yourself.

1. **Create the key.** In the [Apple Developer portal](https://developer.apple.com/account/resources/keys/list), go to **Certificates, Identifiers & Profiles › Keys** and click **+**. Name it, tick **Apple Push Notifications service (APNs)**, and click **Configure**:
   - **Environment:** **Sandbox & Production**. Builds run from Xcode use the sandbox; TestFlight and App Store builds use production. A key limited to one of them can't wake the other, and the relay logs Apple's `BadEnvironmentKeyIdInToken`.
   - **Key restriction:** **Team Scoped (All Topics)**, or **Topic Specific** with your iPhone app's bundle ID.

   Confirm, then **Download** the `.p8` file. Apple lets you download it only once. Note the **Key ID** shown with the key, and your **Team ID** (top right of the portal, or under **Membership details**).

2. **Put the key in `Relay/secrets/`** on the relay's machine. Git and the Docker build both ignore that folder and every `.p8` file, and both compose files mount it read-only into the container at run time, so the key never goes into the repository, the image or the build cache. Keep it readable by you and the relay only:

   ```sh
   mkdir -p secrets && mv ~/Downloads/AuthKey_ABC123DEFG.p8 secrets/
   chmod 700 secrets && chmod 600 secrets/AuthKey_ABC123DEFG.p8
   ```

   On Linux the relay runs as user ID 10001 inside its container, so give it the folder: `sudo chown -R 10001 secrets`. That's for the standard Docker daemon; with rootless Docker or `userns-remap`, container IDs map to other host IDs, so give the folder to whatever host ID 10001 maps to (see Docker's [UID/GID mapping](https://docs.docker.com/engine/security/rootless/uid-gid-mapping/)). Docker Desktop on a Mac reads mounted files as you, so skip that step there.

3. **Add four lines to `.env`** in `Relay/`, next to your other settings:

   ```sh
   RELAY_APNS_KEY_FILE=/run/secrets/AuthKey_ABC123DEFG.p8
   RELAY_APNS_KEY_ID=ABC123DEFG
   RELAY_APNS_TEAM_ID=DEF123GHIJ
   RELAY_APNS_TOPIC=com.example.HealthPane.iPhone
   ```

   `RELAY_APNS_KEY_FILE` is where the container sees the key: `/run/secrets/` followed by its file name. Without Docker, it's the key's path on the machine. `RELAY_APNS_TOPIC` is your iPhone app's bundle ID (your `BUNDLE_ID_PREFIX` from `project.yml` followed by `.HealthPane.iPhone`).

4. **Restart:** `docker compose up -d` (add `-f compose.cloudflare.yaml` for the tunnel). The log, `docker compose logs relay`, says "Apple push key loaded". Set all four or none: with only some, or a key file it can't read, the relay refuses to start and says what's wrong.

The phone sends the relay its push token each time it opens, so open the iPhone app once after setting this up. A Mac can wake it at most once a minute.

## Try it on your Mac first

You don't need a server to try the relay. With Swift installed (Xcode is enough), from the repository root:

```sh
cd Relay
RELAY_SETUP_TOKEN=local-test-token-123 swift run healthpane-relay
```

It listens on `http://<your Mac's name>.local:8080`. Enter that and the token in the Mac app, and pair the iPhone on the same Wi-Fi. Plain HTTP is only for trying it out like this: the apps take an `http` address only for a relay on the same device or the local network.

## Settings

The relay reads these environment variables:

| Variable | Default | Meaning |
| --- | --- | --- |
| `RELAY_SETUP_TOKEN` | (required) | Lets a Mac sign up. At least 16 characters. |
| `RELAY_DATABASE` | `/data/relay.sqlite` in Docker | Where envelopes are stored. |
| `RELAY_RETENTION_DAYS` | `90` | Envelopes a Mac hasn't collected are deleted after this long. |
| `RELAY_MAX_DATASET_MB` | `2000` | The most envelope data kept for one dataset. An upload beyond it is refused until a Mac collects, and the iPhone sends it again ([relay.md](relay.md#how-much-one-dataset-holds)). |
| `RELAY_ABSENCE_DAYS` | `14` | A Mac that hasn't asked the relay anything for this long stops holding envelopes back for the Macs in use ([relay.md](relay.md#when-envelopes-are-deleted)). |
| `RELAY_HOST`, `RELAY_PORT` | `0.0.0.0`, `8080` | Where the relay listens. |
| `RELAY_APNS_KEY_FILE` | (none) | Path to the Apple push key (`.p8`), to wake the iPhone. In Docker, `/run/secrets/<file name>` for a key in `Relay/secrets/`. See [Waking the iPhone](#waking-the-iphone-optional). |
| `RELAY_APNS_KEY_ID`, `RELAY_APNS_TEAM_ID` | (none) | The key's Key ID and your Apple Developer Team ID. |
| `RELAY_APNS_TOPIC` | (none) | The iPhone app's bundle ID. Set all four `RELAY_APNS_*` or none. |
| `LOG_LEVEL` | `info` | `debug` logs more. |

## Without Docker

Install Swift 6.2 or later, then from the repository root:

```sh
cd Relay
swift build -c release
RELAY_SETUP_TOKEN=... .build/release/healthpane-relay
```

It listens on plain HTTP. Put it behind something that adds HTTPS (Caddy, nginx, a tunnel) before using it over the internet.

## Upkeep

- **Updating:** run `git pull`, then `docker compose up -d --build` (add `-f compose.cloudflare.yaml` for the tunnel). For Cloudflare Workers, run `npx wrangler deploy` in `RelayWorker/`.
- **Backups** are optional. Everything on the relay is a copy of data in Apple Health that the iPhone can send again, and it's unreadable without your devices.
- **Storage** stays small: envelopes are deleted once every Mac has collected them, or after the retention period.
- **Removing a device:** in the Mac app, Settings › Devices › Remove unpairs an iPhone: the Mac stops accepting its envelopes and, when it uses a relay, asks the relay to revoke the phone's token (`DELETE /v1/datasets/{id}/devices/{deviceID}`). If the relay can't be reached, or the Mac hasn't connected to it yet, the Mac keeps the request and sends it again each time it connects to the relay or checks it for new data, until the relay confirms. Until then Settings › Devices says the revocation is waiting, and the token still works on the relay, though the Mac doesn't open that phone's envelopes. Stopping or changing the relay drops the request, and the old relay keeps the token until its operator removes it. Forgetting a Mac on the iPhone lets any remaining Mac on that relay revoke the forgotten Mac's token automatically once it applies the updated roster ([devices.md](devices.md#removing-a-device-and-rotating-the-key)); operator intervention is only needed if the last Mac was removed, or to rotate the setup token if you no longer control that device.

## Writing your own relay

The relay is a short, documented HTTP API ([relay.md](relay.md)), so you can host it on anything that can store bytes in order. Treat everything you store as opaque: just never change an envelope's bytes.
