# Platform Migration

This document describes the changes required to update the platform from one version to another. Most of updates require updating Docker containers versions.
Though, some updates may require updating other configuration options. In this case, you should review the updated configuration options and update them accordingly.

> [!TIP]
> If you use the desktop app, keep DESKTOP_CHANNEL in sync with the version of the containers without the "v"/"s" prefix.

## Migrating from upstream Huly

To move an upstream Huly v0.7 install (`hcengineering/huly-selfhost`) to this repository, use
`./migrate-from-huly.sh` - see [guides/migrate-from-huly.md](guides/migrate-from-huly.md).

## v0.7

WARNING: if you are migrating from v6 see [v0.7.204](#v07204) for details.

> [!CAUTION]
> Do not upgrade directly from v6 to v7. Direct upgrades will lock your deployment with MongoDB-specific data, making the future migration significantly more complex. Follow the migration instructions below instead.

### CockroachDB cache: 128 MiB → 512 MiB

The bundled CockroachDB now starts with `--cache=512MiB`. It used to run with its 128 MiB default,
which leaves little or nothing for reads on a busy install. The database can use up to 384 MiB more
memory than before.

An existing install gets the new size the next time the database container is recreated from the
updated files (`docker compose up -d` after `git pull`, `helm upgrade`, or applying the updated
plain manifest), also when `CR_CACHE` is empty or missing from `huly_v7.conf`.

**No changes required** unless the database container has a memory limit below 1152 MiB. In
that case keep the previous size, as described in [CockroachDB Cache](README.md#cockroachdb-cache).

### PostgreSQL as an alternative to CockroachDB

New installs can now run on PostgreSQL instead of CockroachDB: `./setup.sh --db postgres`
(or answer `postgres` when `setup.sh` asks). CockroachDB stays the default and remains
fully supported.

**Existing deployments: no changes required.** A config without `DB_TYPE` is treated as
CockroachDB, and re-running `setup.sh` keeps it that way. `setup.sh` refuses to switch an
existing install to another database, because data is not migrated between them.

### `/_print` is routed by the bundled nginx

The `print` service is part of the default stack and `front` points browsers at
`/_print`, but the `/_print` location in `.huly.nginx` was still commented out, so those
requests ended up at `front`. The location is now enabled.

After `git pull`, restart the bundled nginx so it reads the new `.huly.nginx`:

```bash
docker compose restart nginx
```

If you have edited `.huly.nginx` yourself (for example to uncomment `/_love`, `/_pulse` or
another optional route, as the README describes), `git pull` refuses to overwrite the file.
Keep your edits with:

```bash
git stash
git pull
git stash pop
```

If `git stash pop` reports a conflict in `.huly.nginx` (you had uncommented `/_print`
too), keep a single copy of the `/_print` location.

### Bundled nginx: 1.21.3 → 1.30.8 (security)

The bundled `nginx` container is updated to 1.30.8. Release 1.30.7 fixed the NGINX2Root
vulnerabilities (CVE-2026-123007, CVE-2026-123633, CVE-2026-123634, CVE-2026-121810,
CVE-2026-113425) and the earlier rewrite-module flaw CVE-2026-42945; 1.30.8 adds the fix
for CVE-2026-132779 (excessive CPU usage with `ssl_early_data`). The bundled config uses
both `resolver` and `rewrite`, so it is in scope even though it does not enable HTTP/2.

**No configuration changes required**: `.huly.nginx` works unchanged on 1.30.8. Update
only the nginx container — no data is touched:

```bash
git pull
docker compose pull nginx
docker compose up -d nginx
```

`nginx -s reload` is not enough for a version upgrade: the container must be recreated.

If you run a **host** nginx in front of the stack (server installs), update it as well —
see [Keeping the host nginx up to date](README.md#keeping-the-host-nginx-up-to-date).

### `print` and `kvs` no longer publish host ports

`compose.yml` used to publish `4005` (print) and `8094` (kvs) on every interface of the
host, bypassing `HTTP_BIND` and, on most servers, the host firewall. Neither port is needed
from outside: `print` is meant to be reached through the bundled nginx under `/_print`, and
`kvs` is only used by other services inside the Docker network. The port mappings are
removed, so the only port the stack publishes is the bundled nginx (`HTTP_BIND:HTTP_PORT`).

**No changes required** unless something outside Docker talks to `localhost:4005` or
`localhost:8094`. If it does, publish the port again in your `compose.override.yml`, bound
to the loopback interface:

```yaml
services:
  kvs:
    ports:
      - 127.0.0.1:8094:8094
```

On a PostgreSQL install `compose.override.yml` is not picked up by itself, because the config
sets `COMPOSE_FILE`: add the file to that line as described in
[Choosing a database](README.md#choosing-a-database).

Run `docker compose up -d` after `git pull` to recreate the two containers without the ports.

### Object storage: MinIO → Silo

The upstream MinIO community edition is no longer maintained, so the `minio` service now runs [`pgsty/silo`](https://github.com/pgsty/silo) — a community-maintained MinIO fork that keeps the same S3 API, on-disk format and `MINIO_*` variables.

No data migration is required: the service keeps the `minio` name, port `9000` and the same `files` volume, and `STORAGE_CONFIG` stays unchanged. Run `docker compose pull && docker compose up -d` to switch.

If you use a custom `compose.yml`, also replace the `minio` healthcheck `mc ready local` with `silo healthcheck ready` — the Silo image ships `mcli` instead of `mc`.

### v0.7.423

#### Print Service

`FRONT_URL` is now required for the `print` service. If you have the optional `print` service deployed, add `FRONT_URL` to its environment:

```yaml
print:
  ...
  environment:
    ...
    - FRONT_URL=http${SECURE:+s}://${HOST_ADDRESS}
```

After updating, recreate the container:

```bash
docker compose up -d --force-recreate print
```

### v0.7.382

No changes required.

### v0.7.375

No changes required.

### v0.7.353

No changes required.

### v0.7.350

No changes required.

### v0.7.342

No changes required.

### v0.7.314

No changes required.

### v0.7.311

No changes required.

### v0.7.310

No changes required.

### v0.7.242

No changes required.

### v0.7.235

No changes required.

### v0.7.204

> [!WARNING]
> Use of MongoDB has been deprecated in v7 in favor of CockroachDB and will be completely removed in v8.

Migration to v7 involves backing up your v6 deployment data and restoring it to a fresh v7 installation with CockroachDB.

Migration Steps (command examples shown for Docker on macOS):

1. Make a full backup of your v6 deployment. Run the following command on the **v6** tag of the upstream [`hcengineering/huly-selfhost`](https://github.com/hcengineering/huly-selfhost) repository adjusting the variables to the actual values of your deployment in case they differ from the ones in the sample deployment.

```
  source .env && docker run \
    --network "${DOCKER_NAME}_default" \
    -e SERVER_SECRET="$SECRET" \
    -e TRANSACTOR_URL="ws://transactor:3333" \
    -e STORAGE_CONFIG="minio|minio?accessKey=minioadmin&secretKey=minioadmin" \
    -e ACCOUNT_DB_URL="mongodb://mongodb:27017" \
    -e ACCOUNTS_URL="http://account:3000" \
    -e DB_URL="mongodb://mongodb:27017" \
    -v ./backup-all:/backup \
    -it hardcoreeng/tool:v0.6.504 \
    -- bundle.js backup-all-to-dir /backup \
    --internal true \
    --blobLimit 4096
```

> [!NOTE]
> The v6 backup uses the upstream `hardcoreeng/tool:v0.6.504` image, since v6 deployments were built from upstream Huly images.
>
> This command will write the necessary backup files to the mounted volume. Make sure this volume will be available to your new v7 deployment to restore the data from it. Consider using an absolute path instead of "./backup-all".

2. Set up a fresh v7 deployment by following the standard [deployment instructions](README.md).

3. Restore the data from the backup created in step 1. Make sure the deployment is new and doesn't contain any data as it might result in conflicts during the restore procedure. Run the following command on the main branch of this `platform-selfhost` repository adjusting variables to the actual values of your deployment in case they differ from the ones in the sample deployment. Make sure that the mounted volume is referencing the same path as was used in the backup command.

```
  source .env && docker run \
    --network "${DOCKER_NAME}_huly_net" \
    -e SERVER_SECRET="$SECRET" \
    -e TRANSACTOR_URL="ws://transactor:3333" \
    -e STORAGE_CONFIG="minio|minio?accessKey=minioadmin&secretKey=minioadmin" \
    -e ACCOUNT_DB_URL="${CR_DB_URL}" \
    -e ACCOUNTS_URL="http://account:3000" \
    -e DB_URL="${CR_DB_URL}" \
    -e QUEUE_CONFIG="redpanda:9092" \
    -v ./backup-all:/backup \
    -it platformcollective/tool:${HULY_VERSION} \
    -- bundle.js restore-from-v6-all /backup
```

> [!TIP]
> This procedure doesn't affect the data in the v6 deployment and can be repeated as many times as needed. 

## v0.6

### v0.6.502

<details>

<summary>No changes required.</summary>

- v0.6.501
- v0.6.499
- v0.6.496
- v0.6.482
</details>

### v0.6.471

#### Overview

The new Mail Service, supporting both SMTP and Amazon SES, has been added. If your setup currently uses the `ses` service, you'll need to migrate to the `mail` service.

#### Key Changes

- **Unified Mail Service**: The `mail` service can be configured to send emails via SMTP or Amazon SES, but not both simultaneously.
- **Migration Requirement**: Transitioning from the `ses` service to the `mail` service requires updating your `docker-compose.yaml` file.

#### Migration Steps

1. **Update Configuration**: Replace the `ses` service with the `mail` service in your `docker-compose.yaml` file. Configure the environment variables to match your chosen email service (SMTP or SES).

2. **Rename Environment Variables**: If you're using SES, update your environment variables:
   - Change `ACCESS_KEY` to `SES_ACCESS_KEY`
   - Change `SECRET_KEY` to `SES_SECRET_KEY`
   - Change `REGION` to `SES_REGION`

3. **Integrate the Mail Service**: Use `MAIL_URL` instead of `SES_URL` in `transactor` and `account` containers:

    ```yaml
    account:
      ...
      environment:
        - MAIL_URL=http://mail:8097
      ...
    transactor:
      ...
      environment:
        - MAIL_URL=http://mail:8097
      ...
    ```
4. **Web Push Notifications**: Add `WEB_PUSH_URL` to `transactor` container if you want to use web push notifications:
    ```yaml
    transactor:
      ...
      environment:
        - MAIL_URL=http://mail:8097
        - WEB_PUSH_URL=http://ses:3335
      ...
    ```

### v0.6.466

No changes required.

### v0.6.429

No changes required.

### v0.6.424

Web-push keys have been moved from the `front` service to the `ses` service. If you are using the `ses` service, you will need to update the configuration:

```yaml
  front:
    ...
    environment:
      ...
      # Remove the following lines
      # - PUSH_PUBLIC_KEY=your public key
      # - PUSH_PRIVATE_KEY=your private key
  ses:
    ...
    environment:
      ...
      # Add the following lines
      - PUSH_PUBLIC_KEY=your public key
      - PUSH_PRIVATE_KEY=your private key
```

### v0.6.411

No changes required.

### v0.6.405

No changes required.

### v0.6.377

#### Fulltext Service

Fulltext search functionality has been extracted into a separate `fulltext` service. This service is now required to be running in order to use the fulltext search functionality.

Configuration:

```yaml
  fulltext:
    image: platformcollective/fulltext:${HULY_VERSION}
    ports:
      - 4700:4700
    environment:
      - SERVER_SECRET=${HULY_SECRET}
      - DB_URL=mongodb://mongodb:27017
      - FULLTEXT_DB_URL=http://elastic:9200
      - ELASTIC_INDEX_NAME=huly_storage_index
      - STORAGE_CONFIG=minio|minio?accessKey=minioadmin&secretKey=minioadmin
      - REKONI_URL=http://rekoni:4004
      - ACCOUNTS_URL=http://account:3000
      - STATS_URL=http://stats:4900
    restart: unless-stopped
```

Update the `transactor` service to use the new `fulltext` service:

```yaml
  transactor:
    ...
    environment:
      ...
      - FULLTEXT_URL=http://fulltext:4700
      # Remove the following lines
      # - ELASTIC_URL=http://elastic:9200
      # - ELASTIC_INDEX_NAME=huly_storage_index
      # - REKONI_URL=http://rekoni:4004
```

#### Statistics Service

New statistics service has been added. The serivce is responsible for collecting and storing statistics about the usage of the application.

Configuration:

```yaml
  stats:
    image: platformcollective/stats:${HULY_VERSION}
    ports:
      - 4900:4900
    environment:
      - PORT=4900
      - SERVER_SECRET=${HULY_SECRET}
    restart: unless-stopped
```

Other platform services have been updated to use the new statistics service:

```yaml
  ...
    environment:
      - STATS_URL=http://stats:4900
      ...
```
