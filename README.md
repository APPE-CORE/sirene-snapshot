# sirene-snapshot

Download a dated, verified snapshot of the French **Sirene** business register
(legal units + establishments, Parquet format) from [data.gouv.fr](https://www.data.gouv.fr/datasets/5b7ffc618b4c4169d30727e0/).

## What and why

Insee publishes the full Sirene stock every month on data.gouv.fr, but only the latest files
stay online. If you build analytics on French companies (market sizing, business creation trends,
lead generation), you often need a frozen copy of a given month, for example to compare
before/after a classification change such as the move to NAF rev. 2025.

`sirene-snapshot.sh` is a single Bash script that finds the right resources through the
data.gouv.fr API, checks they belong to the requested month, downloads them with resume and
retries, verifies them, and writes a manifest. It is safe to schedule several times a month:
once a snapshot is complete, later runs exit immediately.

## Features

- Finds `StockUniteLegale` and `StockEtablissement` (Parquet) via the data.gouv.fr API
- Checks the publication month against the requested stock date (exits with code 3 if not published yet)
- Disk-space check before downloading (files + configurable margin)
- Resumable downloads (`curl -C -`), 5 retries, slow-transfer abort
- Integrity checks: exact size vs API metadata, minimum size, Parquet `PAR1` magic bytes at both ends
- `manifest.json` (source, titles, URLs, sizes, licence) + `SHA256SUMS` + `OK` marker
- `--dry-run`: checks API, URLs, HTTP status, Content-Length and Parquet header without downloading
- `--only` to fetch a single file, lock file against overlapping runs
- Optional Telegram notifications (not published yet, final failure, success)
- Cron and systemd timer examples

## Requirements

- Linux, Bash 4+
- `curl`, `jq`, `sha256sum`, `flock`, `numfmt` (coreutils / util-linux)
- About 3 GB of free disk space per snapshot (plus a 2 GB default margin)

## Quick start

```bash
git clone https://github.com/APPE-CORE/sirene-snapshot.git
cd sirene-snapshot

./sirene-snapshot.sh --dry-run                     # current month, nothing downloaded
./sirene-snapshot.sh                               # download this month's stock to ~/data/sirene/
./sirene-snapshot.sh --date 2027-01-01 --dest /srv/sirene
./sirene-snapshot.sh --only StockUniteLegale       # legal units only (~700 MB)
```

Result:

```
~/data/sirene/2027-01-01/
  StockUniteLegale_2027-01-01.parquet
  StockEtablissement_2027-01-01.parquet
  manifest.json
  SHA256SUMS
  OK
```

Schedule it with `examples/crontab.example` or the systemd units in `examples/systemd/`.

## Configuration

| Option / variable | Default | Purpose |
|---|---|---|
| `--date YYYY-MM-DD` | 1st of the current month | Stock month to archive |
| `--dest DIR` / `SIRENE_DEST` | `~/data/sirene` | Root output directory |
| `--only NAME` | both files | `StockUniteLegale` or `StockEtablissement` (repeatable) |
| `--dry-run` | off | Check everything, download nothing |
| `--final` | auto on `SIRENE_FINAL_DAY` | Report failures as final |
| `SIRENE_FINAL_DAY` | `03` | Day of month treated as the last scheduled attempt |
| `SIRENE_MIN_FREE_GB` | `2` | Free-space margin kept on top of the file sizes |
| `--notify-env FILE` / `SIRENE_NOTIFY_ENV` | `~/.config/sirene-snapshot/notify.env` | Telegram settings |

Telegram: copy `notify.env.example` to the notify path and set `TELEGRAM_BOT_TOKEN` and
`TELEGRAM_CHAT_ID`. Without the file, notifications are skipped.

Exit codes: `0` done or already complete, `1` API unreachable, `2` bad usage,
`3` not published yet, `4` not enough disk space, `5` download or integrity failure.

## Project structure

```
sirene-snapshot.sh        the tool
notify.env.example        Telegram settings template
examples/
  crontab.example         monthly schedule + one-off example
  systemd/                service + timer units
```

## Data licence

Sirene data is published by Insee under the Licence Ouverte / Open Licence 2.0.
This tool only downloads it; check Insee's terms for personal data in the establishment file
(some individual entrepreneurs opt out of public dissemination).

## License

MIT - Copyright (c) 2026 APPE-CORE. See [LICENSE](LICENSE).
