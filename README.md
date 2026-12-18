# ERP dev setup

Works on Arch Linux and Ubuntu.

## Install

Run as your normal user, without `sudo`:

```bash
./setup.sh                 # install everything
./setup.sh --with-stripe   # also install the Stripe CLI
./setup.sh --check         # only show what's missing
```

On Arch, this runs a full system upgrade. On Ubuntu, if `snap list docker` shows Docker, sort that out first.

Then log out and back in (reboot if the kernel was upgraded).

## Start

```bash
gh auth login
docker compose up -d       # add --profile redis before "up" for Redis
```

- PostgreSQL: `localhost:5432` (user, password and database are all `erp`)
- Test email inbox: http://localhost:8025

If you use `nvm`, run `nvm use` in this folder to switch to Node 24.

## Payment keys

Put your Razorpay or Stripe **test** keys in `.env`, which the script creates. Never commit that file.
