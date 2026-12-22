# Companion

Lets an AI agent (or you) look through the Aidoku library from a terminal and add or remove manga.

```
Aidoku on the phone  <->  relay (server/)  <->  aidokuctl on a Mac (cli/)
```

- **App** (`Aidoku/Core/Companion`): off by default. When opened, it applies the queued changes and uploads its library, reading history, categories and source list.
- **Relay** (`server/relay.py`): keeps the latest upload and the queue. Python standard library only.
- **aidokuctl** (`cli/`): reads the relay, and runs the phone's sources on the Mac with AidokuRunner to search and browse them.

## Relay

Listens on loopback and expects a reverse proxy to add TLS (allow bodies of 16 MB).

```sh
AIDOKU_RELAY_TOKEN=$(openssl rand -hex 32) AIDOKU_RELAY_DB=relay.db python3 server/relay.py
```

Whoever has the token can read and change the library, so treat it like a password.

## aidokuctl

```sh
cd cli && swift build -c release && cp .build/release/aidokuctl /usr/local/bin/
aidokuctl configure https://relay.example.com   # asks for the token
aidokuctl pair                                  # QR code for the phone
aidokuctl --help
```

Sites block addresses that ask too much, so requests are spaced out per site (4 to 6 seconds, at most 20 in 10 minutes), across commands. A site that times out, closes the connection or answers 403 or 429 is paused for 5 minutes, then 30, then 2 hours; `status` shows it and `resume` ends it. Answers are reused for an hour unless `--refresh` is given. To change the pace of a source, name it in `~/.config/aidokuctl/limits.json`:

```json
{ "zh.copymanga": { "interval": 1, "maxRequests": 60 } }
```

Not supported: sources that need a login or a Cloudflare check, and sources in the old 0.6 format.

## Tests

```sh
(cd server && python3 -m unittest)
(cd cli && swift test)
```

The app side is covered by `AidokuTests/CompanionTests.swift`.
