# Deploying Pulse Monitor on AWS (EC2 + Docker Compose + HTTPS)

This guide deploys everything on **one EC2 instance** using Docker Compose, served over **HTTPS** at
`https://pulse-monitor.adityadey.xyz` through Caddy (automatic Let's Encrypt certificates).

No Elastic IP is used. The instance's public IP changes when it is stopped and started, so the domain's
DNS `A` record has to be updated when that happens (Section 10). Nothing needs rebuilding in that case.

## 1. Architecture

| Piece | How it runs | Exposed |
|---|---|---|
| Caddy (HTTPS proxy) | container `caddy` | 80, 443 |
| Next.js web app | container `web` (`npm start`) | internal only (3000) |
| Socket.IO server | container `socket` (`npm run socket`) | internal only (3001) |
| BullMQ worker | container `worker` (`npm run worker`) | none |
| PostgreSQL 17 | container `postgres` | internal only |
| Redis 7 | container `redis` | internal only |

Caddy sends `/socket.io/*` to the socket server and everything else to the web app, all on one domain.
That means one certificate and no CORS problems.

External services: GitHub OAuth, Google OAuth, Cloudinary, SendGrid.

The web, socket and worker containers share one image, built once from the `Dockerfile`.

> The files in Section 3 are in the repo. Review them and test the build before relying on them.

## 2. Prerequisites

- An AWS account, with a budget alert set (Billing -> Budgets).
- The domain `adityadey.xyz`, with access to its DNS settings.
- The code on GitHub.
- A GitHub OAuth app and a Google OAuth client.
- A Cloudinary account.
- A SendGrid API key, with the sender email verified.
- `ssh` on your machine.

## 3. Deployment files in the repo

- `Dockerfile`: builds the app image (Node 22, Prisma client, `next build`).
- `.dockerignore`: keeps `node_modules`, `.next`, `.env*` and `.git` out of the image.
- `docker-compose.prod.yml`: postgres, redis, web, socket, worker and caddy.
- `Caddyfile`: the HTTPS reverse proxy routing.

Key points:
- Only `web` has a `build:` section and is tagged `pulse-monitor:latest`. `socket` and `worker` reuse that image, so the app is built once.
- `web` and `socket` publish **no ports**. Only Caddy (80 and 443) is reachable from outside.
- Postgres and Redis publish no ports either.
- Dev dependencies stay in the image on purpose: the worker and socket scripts use `tsx`.
- The Dockerfile raises Node's heap limit for the build only (`NODE_OPTIONS=--max-old-space-size=1536`).

`Caddyfile`:
```
{$DOMAIN} {
    handle /socket.io/* {
        reverse_proxy socket:3001
    }
    handle {
        reverse_proxy web:3000
    }
}
```

Build memory: `next build` needs roughly 2 GB or more. On a `t3.small`, **add swap before the first build** (Section 5).
If it still fails with "JavaScript heap out of memory", use a `t3.medium` (4 GB) just for building, or raise the swap size.

### Prisma migrations must be complete

The server creates its database only from `prisma/migrations`. If you change `schema.prisma` and only run `prisma db push`
locally, your local database has the new tables but a fresh server does not, and pages fail with
`The table public.<Name> does not exist` (error code `P2021`).

Always create schema changes with a migration and commit the generated folder:
```powershell
npx prisma migrate dev --name <what_changed>
```

## 4. AWS setup

1. Choose one region and use it for everything.
2. **EC2 -> Launch instance**
   - AMI: Ubuntu 24.04 LTS
   - Type: `t3.small` (2 GB RAM). `t3.micro` runs out of memory during the build.
   - Storage: 30 GB gp3
   - Key pair: create a new one and download the `.pem` file.
3. **Security group** inbound rules:

   | Port | Source |
   |---|---|
   | 22 | your IP only |
   | 80 | anywhere (needed for certificate issuing and the HTTP to HTTPS redirect) |
   | 443 | anywhere |

   Do **not** open 3000, 3001, 5432 or 6379.
4. **No Elastic IP.** The instance gets an auto-assigned public IPv4 address
   (EC2 -> Instances -> "Public IPv4 address"). Below, `<IP>` means that address.
   It **changes every time the instance is stopped and started** (not on a plain reboot). See Section 10.

## 5. DNS

In the DNS settings for `adityadey.xyz`, create an `A` record:

| Type | Name | Value | TTL |
|---|---|---|---|
| A | `pulse-monitor` | `<IP>` | 60 seconds (low, so changes spread quickly) |

Check that it resolves before starting Caddy:
```powershell
nslookup pulse-monitor.adityadey.xyz
```
It must return `<IP>`. Caddy can't get a certificate until it does.

## 6. Prepare the server

```powershell
ssh -i pulse-key.pem ubuntu@<IP>
```

On the server:

```bash
sudo apt update && sudo apt -y upgrade
curl -fsSL https://get.docker.com | sudo sh
sudo usermod -aG docker ubuntu
exit
```

SSH back in so the group change applies, then:

```bash
git clone https://github.com/AdityaDey4/Pulse-Monitor.git app
cd app
```

Use a deploy key or a personal access token if the repo is private.

Add swap (needed for builds on a 2 GB instance):

```bash
sudo fallocate -l 4G /swapfile && sudo chmod 600 /swapfile
sudo mkswap /swapfile && sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
free -h
```

## 7. Configure the environment

Create `.env` in `~/app` on the server (`nano .env`). It must be named exactly `.env`: Compose reads it for the
`${...}` values in `docker-compose.prod.yml`, and passes it into the containers.

```env
DOMAIN=pulse-monitor.adityadey.xyz

POSTGRES_PASSWORD=<long random alphanumeric password>
DATABASE_URL=postgresql://pulse:<same password>@postgres:5432/pulse_monitor
REDIS_HOST=redis
REDIS_PORT=6379

AUTH_SECRET=<output of: openssl rand -base64 32>
AUTH_TRUST_HOST=true
AUTH_URL=https://pulse-monitor.adityadey.xyz
AUTH_GITHUB_ID=...
AUTH_GITHUB_SECRET=...
AUTH_GOOGLE_ID=...
AUTH_GOOGLE_SECRET=...

SOCKET_PORT=3001
NEXT_PUBLIC_APP_URL=https://pulse-monitor.adityadey.xyz
NEXT_PUBLIC_SOCKET_URL=https://pulse-monitor.adityadey.xyz

CLOUDINARY_CLOUD_NAME=...
CLOUDINARY_API_KEY=...
CLOUDINARY_API_SECRET=...

SMTP_FROM_NAME=Pulse Monitor
SMTP_FROM_EMAIL=<verified SendGrid sender>
SENDGRID_API_KEY=...
```

Notes:
- The URLs have **no port**: Caddy serves on the standard 443.
- Hosts must be `postgres` and `redis` (the Docker service names), not `localhost`.
- `POSTGRES_PASSWORD` and the password inside `DATABASE_URL` must be identical. Use letters and digits only to avoid URL-encoding problems.
- Don't wrap values in quotes.
- `AUTH_URL` is read by Auth.js itself (it isn't referenced in the app code). Without it, Auth.js can guess the wrong address and send `localhost` as the OAuth callback.
- `chmod 600 .env`, and never commit it.
- `NEXT_PUBLIC_*` values are baked in at build time. After changing them, rebuild.
- Use new production secrets (`AUTH_SECRET`, DB password), not your local ones.

## 8. Configure the OAuth apps

A GitHub OAuth app accepts **only one callback URL**. Use a separate OAuth app for production, so your local
`http://localhost:3000` setup keeps working.

**GitHub** -> Settings -> Developer settings -> OAuth Apps:
- Homepage URL: `https://pulse-monitor.adityadey.xyz`
- Authorization callback URL: `https://pulse-monitor.adityadey.xyz/api/auth/callback/github`
- Leave "Allow wildcard matching" unticked.

**Google** -> Google Cloud Console -> Credentials -> your OAuth client:
- Authorized JavaScript origin: `https://pulse-monitor.adityadey.xyz`
- Authorized redirect URI: `https://pulse-monitor.adityadey.xyz/api/auth/callback/google`

**SendGrid**: make sure `SMTP_FROM_EMAIL` is a verified sender.

## 9. Build, migrate, start

```bash
cd ~/app
docker compose -f docker-compose.prod.yml build web
docker compose -f docker-compose.prod.yml up -d postgres redis
docker compose -f docker-compose.prod.yml run --rm web npx prisma migrate deploy
docker compose -f docker-compose.prod.yml up -d
```

Check before starting that Compose sees your variables:
```bash
docker compose -f docker-compose.prod.yml config | grep -E "DOMAIN|POSTGRES_PASSWORD|NEXT_PUBLIC"
```
There must be no "variable is not set" warnings.

Then verify:

```bash
docker compose -f docker-compose.prod.yml ps
docker compose -f docker-compose.prod.yml logs --tail 50 caddy     # look for a certificate being obtained
docker compose -f docker-compose.prod.yml logs -f web socket worker
```

Open `https://pulse-monitor.adityadey.xyz` and check:
1. The page loads with a valid certificate.
2. GitHub and Google sign-in both work.
3. You can create a monitor, and the worker runs checks.
4. Live updates arrive (browser dev tools -> Network -> WS shows a `socket.io` connection).
5. A down alert sends an email.

## 10. Restarts and IP changes (no Elastic IP)

| Action | Public IP changes? | What to do |
|---|---|---|
| `docker compose restart` / container crash | No | Nothing. |
| Instance **reboot** (EC2 -> Reboot, or `sudo reboot`) | No | Nothing. Docker starts on boot and `restart: unless-stopped` brings the containers back. |
| Instance **stop, then start** (including a stop caused by AWS maintenance) | **Yes** | Update the DNS record (below). |

### After a stop and start

Only the DNS record needs to change. The app, the OAuth callbacks and the `.env` all use the **domain**,
so there is **no rebuild and no `.env` change**.

1. Get the new IP from the EC2 console (or from the server: `curl -s http://checkip.amazonaws.com`).
2. In your DNS settings, change the `A` record for `pulse-monitor` to the new IP.
3. Wait for DNS to update (about a minute with a 60-second TTL) and check:
   ```powershell
   nslookup pulse-monitor.adityadey.xyz
   ```
4. Open `https://pulse-monitor.adityadey.xyz`.
5. SSH uses the new IP too: `ssh -i pulse-key.pem ubuntu@<new IP>`. If you limited port 22 to your own IP, that rule doesn't change.

Until the record is updated, the site is unreachable. Caddy keeps the existing certificate in the `caddy_data`
volume and renews it automatically (about 30 days before expiry), as long as DNS points at the server when
the renewal happens.

### Reducing the hassle

- Don't stop the instance; reboot it instead if you only need a restart.
- Keep the DNS TTL low (60 seconds).
- Or attach an Elastic IP later and set the `A` record once. AWS now charges for every public IPv4 address, including the auto-assigned one, so an Elastic IP costs about the same.

## 11. Day-to-day operations

Redeploy after pushing changes:

```bash
cd ~/app
git pull
docker compose -f docker-compose.prod.yml build web
docker compose -f docker-compose.prod.yml run --rm web npx prisma migrate deploy
docker compose -f docker-compose.prod.yml up -d
```

`.env` is not in git, so `git pull` doesn't bring new variables: add them to the server's `.env` first.
`.env` changes reach a container only when it is recreated:
```bash
docker compose -f docker-compose.prod.yml up -d --force-recreate web socket worker
```

Other useful commands:

```bash
docker compose -f docker-compose.prod.yml logs -f worker      # follow one service's logs
docker compose -f docker-compose.prod.yml restart worker      # restart one service
docker compose -f docker-compose.prod.yml down                # stop everything (data volumes are kept)
docker image prune -f                                         # reclaim disk from old images
```

Do **not** run `down -v`; it deletes the database, Redis and certificate volumes.

### Viewing the database

On the server (`User` needs the double quotes because of the capital letter):

```bash
cd ~/app
docker compose -f docker-compose.prod.yml exec postgres psql -U pulse -d pulse_monitor -c '\dt'
docker compose -f docker-compose.prod.yml exec postgres psql -U pulse -d pulse_monitor -c '\d "User"'
docker compose -f docker-compose.prod.yml exec postgres psql -U pulse -d pulse_monitor -c 'SELECT id, email, name FROM "User";'
```

For a GUI (DBeaver, TablePlus, Prisma Studio), use an SSH tunnel and publish Postgres on the server's loopback only,
by adding this to the `postgres` service:
```yaml
    ports: ["127.0.0.1:5432:5432"]
```
Then `docker compose -f docker-compose.prod.yml up -d postgres`, and on your machine (leave it open; local port 5433
avoids clashing with a local Postgres):
```powershell
ssh -i pulse-key.pem -N -L 5433:127.0.0.1:5432 ubuntu@<IP>
```
Connect to host `localhost`, port `5433`, database `pulse_monitor`, user `pulse`. Never open 5432 in the security group.

## 12. Backups and security

- **Database dump:**
  ```bash
  docker compose -f docker-compose.prod.yml exec -T postgres pg_dump -U pulse pulse_monitor | gzip > backup-$(date +%F).sql.gz
  ```
  Copy dumps to S3, and automate with cron.
- **EBS snapshots:** EC2 -> Lifecycle Manager, daily.
- **Alarms:** CloudWatch alarm on the instance status check and CPU.
- **Hardening:** `sudo apt install unattended-upgrades`; keep SSH limited to your IP.
- **Secrets:** if a secret was ever pasted somewhere public (chat, screenshot, commit), rotate it.
  To change the database password, change it inside the running database as well:
  ```bash
  docker compose -f docker-compose.prod.yml exec postgres psql -U pulse -d pulse_monitor -c "ALTER USER pulse PASSWORD 'NEW_PASSWORD';"
  ```
  then update both `POSTGRES_PASSWORD` and `DATABASE_URL` in `.env` and recreate web, socket and worker.

## 13. Troubleshooting

| Symptom | Likely cause |
|---|---|
| Compose warns "variable is not set" | `.env` is missing, misnamed (for example `.env.production`) or in the wrong folder. It must be `~/app/.env`. |
| Postgres container keeps restarting | `POSTGRES_PASSWORD` was blank. Fix `.env`; if the volume was created with a blank password and has no real data yet, `down -v` and start again. |
| Caddy has no certificate | DNS doesn't point at the current IP yet, or ports 80/443 are closed. Check `logs caddy`. |
| Site unreachable after a stop/start | The public IP changed. Update the DNS `A` record (Section 10). |
| GitHub: "redirect_uri is not associated with this application" | The OAuth app's callback URL doesn't match, or `AUTH_URL` is missing so Auth.js sent `localhost`. Set `AUTH_URL` and recreate the containers. |
| Login shows `AccessDenied` | A database error in the sign-in callback (missing tables because migrations weren't applied), or the GitHub account has no email. Check `logs web`. |
| Page says "This page couldn't load" | Read `docker compose -f docker-compose.prod.yml logs --tail 100 web` for the error with that digest. `P2021` means a missing table: a migration is missing from the repo. |
| Live updates don't connect | `NEXT_PUBLIC_SOCKET_URL` wrong at build time (fix and rebuild), or the Caddy `/socket.io/*` route is broken. |
| Build killed or "heap out of memory" | Add swap (Section 6) or build on a `t3.medium`. |
| Build fails with a missing module | A file is missing from git. Run `npm run build` locally first. A stale `.next` folder can also cause odd type errors: delete it and rebuild. |
| `prisma migrate deploy` can't connect | Wrong `DATABASE_URL` host (must be `postgres`) or the password doesn't match `POSTGRES_PASSWORD`. |
| Worker not processing | Check `logs worker`; confirm `REDIS_HOST=redis`. |
| Emails not sent | SendGrid sender not verified, or invalid API key. |

## 14. Moving to managed services later (optional)

- **RDS PostgreSQL:** private subnet, allow 5432 only from the EC2 security group; set `DATABASE_URL` to the RDS endpoint; remove the `postgres` service.
- **ElastiCache Redis:** same VPC; choose a cluster without in-transit encryption, because `src/lib/redis.ts` only sets host and port (no TLS or password); set `REDIS_HOST`; remove the `redis` service.
- **Fixed address:** attach an Elastic IP, or move to an ALB so the IP no longer matters.
