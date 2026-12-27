# backup-pull

A NAS collects the backups of a server, instead of the server writing them to the NAS. Whoever takes over the server finds no password, mount or key that reaches the copies.

It is the official Alpine image with `rsync` and `ssh`, and one script, `pull.sh`. It opens no port.

## What it does

Every Saturday at `RUN_HOUR`, local time. If it fails, again every 6 hours until Sunday at 18:00. That suits a NAS that is on at the weekend and off the rest of the week.

1. **Dumps** (`DUMPS`): collected apart, and accepted only if they are recent, every checksum matches and there is no file more or less. The last 8 are kept, in `dumps/<date>`.
2. **Folders** (`MIRRORS`), in `files/<name>`. First it compares: if more than 5 % of a folder would be deleted or changed (and more than 500 files), or everything would be deleted, that folder is not touched and the others go on. That is what ransomware or a mistake looks like.
3. The result goes to [ntfy](https://ntfy.sh), and to [healthchecks.io](https://healthchecks.io) if it is set.

**It keeps no versions of the folders.** A change below the limit replaces the copy, so it needs snapshots made by the NAS itself, out of reach of this container.

## The server

An account whose key can only read, for example in its `authorized_keys`:

```
restrict,from="<address of the NAS>",command="/usr/bin/rrsync -ro /export" ssh-ed25519 AAAA...
```

`/export` has the folders of `MIRRORS` and that of `DUMPS`, which needs two more files: `SHA256SUMS`, with every file (`sha256sum` format, relative paths), and `CREATED`, with the time in seconds since 1970. Both have to be written last.

## The NAS

```yaml
services:
  backup-pull:
    image: ghcr.io/qtekfun/backup-pull:0.1.0
    restart: unless-stopped
    environment:
      TZ: Europe/Madrid
      SOURCE_HOST: server.example.org
      SOURCE_HOST_KEY: ssh-ed25519 AAAA...
      MIRRORS: |
        photos||
        cloud||/cache/ *.log
    volumes:
      - /volume1/backup_pull/data:/backup
      - /volume1/backup_pull/state:/state
    read_only: true
    tmpfs: [/tmp]
    cap_drop: [ALL]
    cap_add: [CHOWN, DAC_OVERRIDE, FOWNER]
    security_opt: ["no-new-privileges:true"]
```

The first start makes the key of the NAS and prints the public part in the log. The private one stays in `state`.

| Variable | Default | |
|---|---|---|
| `SOURCE_HOST`, `SOURCE_HOST_KEY` | | The server and its identity: type and key, the first two fields of its `/etc/ssh/ssh_host_ed25519_key.pub`. Another server is refused |
| `SOURCE_USER`, `SOURCE_PORT` | `backup`, `22` | |
| `MIRRORS` | | One folder per line: `name\|old copy\|patterns to skip`. The old copy is a folder below `/seed`, to take from there the files that are the same and not over the network |
| `DUMPS` | `dumps/current` | Empty: there are no dumps |
| `RUN_HOUR`, `RETRY_HOURS` | `6`, `6` | |
| `MAX_PERCENT`, `MIN_LIMIT` | `5`, `500` | Limit of files deleted or changed in one run |
| `MAX_DUMP_AGE_HOURS`, `KEEP_DUMPS` | `48`, `8` | |
| `NTFY_URL`, `NTFY_TOKEN` | | Topics: `NTFY_OK_TOPIC` (`homelab-warnings`), `NTFY_ALERT_TOPIC` (`homelab-alerts`) |
| `HC_PING_URL` | | |

In the console of the container: `pull check` (what can be read; copies nothing), `pull now`, `pull force <name>` (accepts many changes in that folder) and `pull key`.

## Versions

[Semantic versioning](https://semver.org). A tag `vX.Y.Z` tests, builds and publishes `ghcr.io/qtekfun/backup-pull:X.Y.Z`. It is built for x86-64 only. There is no `latest`: a new version reaches a NAS only when somebody changes the number there.

## Checks

Every change builds the image, runs the tests against a simulated server and looks for vulnerabilities (Grype), and audits the script, the Dockerfile and the workflows (ShellCheck, hadolint, actionlint, zizmor). A version is not published if the tests fail or there is a serious vulnerability with a fix. The published version is scanned again every week, and Dependabot proposes the updates of the base image and of the actions.


```sh
docker build -t backup-pull:test . && tests/run.sh
```
