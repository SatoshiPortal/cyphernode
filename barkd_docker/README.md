# barkd

Bark wallet daemon for the `ark` feature. Built from the scuttle fork at the
commit pinned in the Dockerfile; override `SCUTTLE_COMMIT` to move it.

The container needs Cyphernode's bitcoind, Bitcoin Core 28 or later with
txindex on, and an Ark server reachable at `ARK_SERVER_URL`. On first boot it
generates a bearer token, waits until bitcoind has finished its initial sync
and creates the wallet. Coins the server pays out at expiry land in the
wallet's own on-chain wallet. Back up the datadir: it holds the seed.

```
docker build -t cyphernode/barkd:v0.9.0-dev-local barkd_docker/
```

## Maintenance

**Restart to prune.** The entrypoint drops the wallet's old coin-state rows
before starting barkd, so a wallet that has become slow at joining rounds
(`last_refresh` in `ark_getinfo` stops advancing, barkd logs "attestation is
invalid" or "Failed to join round") recovers with `docker restart` of the
barkd container.

**Recreate from seed.** When the Ark server has marked coins spent that the
wallet still shows, barkd retries them in every round and never recovers on
its own (`needs_refresh_sat` stays up, every refresh fails "unusable inputs").
A wallet created again from its own seed takes the server's view and
recovers what the server still owes it:

1. Wait until no payment, board or offboard is in progress (`ark_getjob`
   shows none `pending`), then stop barkd. Keep a copy of the datadir.
2. Move the datadir aside and make a new one with only `auth_token` and
   `config.toml` copied from the old one.
3. Next to the datadir (in the Ark data path), write `restore.json`:
   `{"mnemonic":"<words>","birthday_height":<height>}`, with the words from
   the old datadir's `mnemonic` file and a block before the wallet's first
   board.
4. Start barkd. Finding no wallet, it creates one from `restore.json`
   instead of a new seed, then deletes the file.

The new wallet numbers its movements from 1 again. barkd starts a new wallet
generation, and the proxy restarts its history cursors and keeps older
movement ids apart. Payments already called back are recognized by their
VTXOs and not called back again.

Do both on a quiet wallet: no sends, boards or offboards in flight.

Before upgrading an existing wallet, finish any pending invoice payments
made by direct Ark transfer and reconcile their callbacks with the previous
adapter. Keep the payment journal when switching versions. A historical
outgoing transfer to the invoice without a Lightning receipt requires
reconciliation before the adapter will submit that invoice again.
