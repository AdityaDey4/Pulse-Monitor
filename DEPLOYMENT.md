# Deploying Pulse Monitor on AWS (EC2 + Docker Compose)

This guide deploys everything on **one EC2 instance** using Docker Compose.
It starts with plain HTTP on the server's IP, and Section 13 covers adding a domain and HTTPS later with Caddy.

## 1. Architecture

| Piece | How it runs | Port |
|---|---|---|
| Next.js web app | container `web` (`npm start`) | 3000 |
| Socket.IO server | container `socket` (`npm run socket`) | 3001 |
| BullMQ worker | container `worker` (`npm run worker`) | none |
| PostgreSQL 17 | container `postgres` | internal only |
| Redis 7 | container `redis` | internal only |

External services: GitHub OAuth, Cloudinary, SendGrid. Google OAuth needs HTTPS, so it only works after Section 13.

The web, socket and worker containers share one image, built from the `Dockerfile`.

> The files in Section 3 are drafts. Review them and test the build before relying on them.

## 2. Prerequisites

- An AWS account, with a budget alert set (Billing -> Budgets).
- The code on GitHub.
- A GitHub OAuth app.
- A Cloudinary account.
- A SendGrid API key, with the sender email verified.
- `ssh` on your machine.

## 3. Add deployment files to the repo

### `Dockerfile` (project root)

```dockerfile
FROM node:22-slim
RUN apt-get update && apt-get install -y openssl ca-certificates && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY package*.json ./
RUN npm ci
COPY . .

# NEXT_PUBLIC_* values are baked in at build time
ARG NEXT_PUBLIC_APP_URL
ARG NEXT_PUBLIC_SOCKET_URL
ENV NEXT_PUBLIC_APP_URL=$NEXT_PUBLIC_APP_URL NEXT_PUBLIC_SOCKET_URL=$NEXT_PUBLIC_SOCKET_URL

# placeholder so prisma.config.ts and the build don't fail
ENV DATABASE_URL=postgresql://x:x@localhost:5432/x
# raise Node's heap limit for the build only (not persisted into the runtime image)
RUN npx prisma generate && NODE_OPTIONS=--max-old-space-size=1536 npm run build
CMD ["npm", "start"]
```

Dev dependencies are kept on purpose: the worker and socket scripts use `tsx`.

### `.dockerignore` (project root)

```
node_modules
.next
.env*
.git
```

### `docker-compose.prod.yml` (project root)

```yaml
services:
  postgres:
    image: postgres:17
    restart: unless-stopped
    environment:
      POSTGRES_USER: pulse
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      POSTGRES_DB: pulse_monitor
    volumes:
      - postgres_data:/var/lib/postgresql/data

  redis:
    image: redis:7-alpine
    restart: unless-stopped
    volumes:
      - redis_data:/data

  # Only "web" builds the image. socket and worker reuse it (no build section),
  # so the app is built once, not three times in parallel.
  web:
    image: pulse-monitor:latest
    build:
      context: .
      args:
        NEXT_PUBLIC_APP_URL: ${NEXT_PUBLIC_APP_URL}
        NEXT_PUBLIC_SOCKET_URL: ${NEXT_PUBLIC_SOCKET_URL}
    env_file: .env
    restart: unless-stopped
    depends_on: [postgres, redis]
    command: npm start
    ports: ["3000:3000"]

  socket:
    image: pulse-monitor:latest
    env_file: .env
    restart: unless-stopped
    depends_on: [postgres, redis, web]
    command: npm run socket
    ports: ["3001:3001"]

  worker:
    image: pulse-monitor:latest
    env_file: .env
    restart: unless-stopped
    depends_on: [postgres, redis, web]
    command: npm run worker

volumes:
  postgres_data:
  redis_data:
```

Postgres and Redis publish no ports, so they are reachable only from inside the Docker network.

Build memory: `next build` needs roughly 2 GB or more. On a `t3.small`, **add swap before the first build** (Section 5).
If it still fails with "JavaScript heap out of memory", use a `t3.medium` (4 GB) just for building, or raise the swap size.

Commit and push these files.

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
   | 3000 | anywhere (or your IP while testing) |
   | 3001 | anywhere (or your IP while testing) |

   Do **not** open 5432 or 6379.
4. **No Elastic IP is used in this setup.** The instance gets an auto-assigned public IPv4 address.
   Below, `<IP>` means that public IP (EC2 -> Instances -> "Public IPv4 address").
   **Important:** this IP **changes every time the instance is stopped and started** (not on a plain reboot).
   See Section 10 for what to do when it changes.

## 5. Prepare the server

```bash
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

If builds get killed for lack of memory, add swap:

```bash
sudo fallocate -l 2G /swapfile && sudo chmod 600 /swapfile
sudo mkswap /swapfile && sudo swapon /swapfile
```

## 6. Configure the environment

Create `.env` on the server (`nano .env`), replacing `<IP>`:

```env
POSTGRES_PASSWORD=<long random password>
DATABASE_URL=postgresql://pulse:<same password>@postgres:5432/pulse_monitor
REDIS_HOST=redis
REDIS_PORT=6379

AUTH_SECRET=<output of: openssl rand -base64 32>
AUTH_TRUST_HOST=true
AUTH_GITHUB_ID=...
AUTH_GITHUB_SECRET=...
AUTH_GOOGLE_ID=
AUTH_GOOGLE_SECRET=

SOCKET_PORT=3001
NEXT_PUBLIC_APP_URL=http://<IP>:3000
NEXT_PUBLIC_SOCKET_URL=http://<IP>:3001

CLOUDINARY_CLOUD_NAME=...
CLOUDINARY_API_KEY=...
CLOUDINARY_API_SECRET=...

SMTP_FROM_NAME=Pulse Monitor
SMTP_FROM_EMAIL=<verified SendGrid sender>
SENDGRID_API_KEY=...
```

Notes:
- URL-encode special characters in the database password inside `DATABASE_URL`.
- `chmod 600 .env`, and never commit it.
- `NEXT_PUBLIC_*` values are baked in at build time. After changing them, rebuild.

## 7. Configure the GitHub OAuth app

GitHub -> Settings -> Developer settings -> OAuth Apps:

- Homepage URL: `http://<IP>:3000`
- Authorization callback URL: `http://<IP>:3000/api/auth/callback/github`

Google login is skipped for now: Google rejects `http://<IP>` redirect URIs.
SendGrid: make sure `SMTP_FROM_EMAIL` is a verified sender.

## 8. Build, migrate, start

```bash
docker compose -f docker-compose.prod.yml build
docker compose -f docker-compose.prod.yml up -d postgres redis
docker compose -f docker-compose.prod.yml run --rm web npx prisma migrate deploy
docker compose -f docker-compose.prod.yml up -d
```

## 9. Verify

```bash
docker compose -f docker-compose.prod.yml ps
docker compose -f docker-compose.prod.yml logs -f web socket worker
```

Then open `http://<IP>:3000` and check:
1. The page loads and GitHub sign-in works.
2. You can create a monitor, and the worker runs checks.
3. Live updates arrive (browser dev tools -> Network -> WS shows a `socket.io` connection).
4. A down alert sends an email.

## 10. Restarts and IP changes (no Elastic IP)

Which restart are you doing?

| Action | Public IP changes? | What to do |
|---|---|---|
| `docker compose restart` / container crash | No | Nothing. |
| Instance **reboot** (EC2 -> Reboot, or `sudo reboot`) | No | Nothing. Docker starts on boot and `restart: unless-stopped` brings the containers back. |
| Instance **stop, then start** (including stop to save cost, or a stop caused by AWS maintenance) | **Yes** | Follow the steps below. |

Until you update the IP, the site looks broken: the page may load at the new IP, but GitHub login fails
(the callback URL points at the old IP) and live updates fail (the socket URL baked into the build is the old IP).

### Steps after the IP changes

1. Get the new IP from the EC2 console, or on the server:
   ```bash
   curl -s http://checkip.amazonaws.com
   ```
2. SSH in with the new IP and update the URLs in `.env`:
   ```bash
   cd ~/app
   NEW_IP=<new ip>
   sed -i -E "s#^(NEXT_PUBLIC_APP_URL|NEXT_PUBLIC_SOCKET_URL)=http://[^:]+:#\1=http://${NEW_IP}:#" .env
   grep -E "URL" .env     # check that both lines show the new IP
   ```
3. **Rebuild** (required: `NEXT_PUBLIC_*` values are baked in at build time) and restart:
   ```bash
   docker compose -f docker-compose.prod.yml build
   docker compose -f docker-compose.prod.yml up -d
   ```
   The database and Redis data are kept (they live in Docker volumes).
4. Update the GitHub OAuth app (Settings -> Developer settings -> OAuth Apps):
   - Homepage URL: `http://<new ip>:3000`
   - Callback URL: `http://<new ip>:3000/api/auth/callback/github`
5. If you restricted ports 3000 or 3001 in the security group to your own IP, update that too if your IP changed.
6. Open `http://<new ip>:3000` and verify as in Section 9.

### Avoiding all of this

- Don't stop the instance; reboot it instead if you only need a restart.
- Or attach an Elastic IP later (free while attached to a running instance; AWS charges for public IPv4 addresses in general, so check current pricing).
- Or use a domain name (Section 13). With a domain, you only update the DNS record when the IP changes, and no rebuild is needed.

## 11. Day-to-day operations

Redeploy after pushing changes:

```bash
cd ~/app
git pull
docker compose -f docker-compose.prod.yml build
docker compose -f docker-compose.prod.yml run --rm web npx prisma migrate deploy
docker compose -f docker-compose.prod.yml up -d
```

Other useful commands:

```bash
docker compose -f docker-compose.prod.yml logs -f worker      # follow one service's logs
docker compose -f docker-compose.prod.yml restart worker      # restart one service
docker compose -f docker-compose.prod.yml down                # stop everything (data volumes are kept)
```

Do **not** run `down -v`; it deletes the database and Redis volumes.

## 12. Backups and security

- **Database dump:**
  ```bash
  docker compose -f docker-compose.prod.yml exec -T postgres pg_dump -U pulse pulse_monitor | gzip > backup-$(date +%F).sql.gz
  ```
  Copy dumps to S3, and automate with cron.
- **EBS snapshots:** EC2 -> Lifecycle Manager, daily.
- **Alarms:** CloudWatch alarm on the instance status check and CPU.
- **Hardening:** `sudo apt install unattended-upgrades`; keep SSH limited to your IP; once on HTTPS, close 3000 and 3001.
- Until HTTPS is set up, logins and cookies travel unencrypted, so don't put real users on it.

## 13. Adding a domain and HTTPS (Caddy) later

1. Point an `A` record for your domain (for example `pulse.example.com`) at the instance's public IP.
2. Add a `Caddyfile` in the project root:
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
3. Add the service and volume to `docker-compose.prod.yml`:
   ```yaml
     caddy:
       image: caddy:2
       restart: unless-stopped
       ports: ["80:80", "443:443"]
       environment:
         DOMAIN: ${DOMAIN}
       volumes:
         - ./Caddyfile:/etc/caddy/Caddyfile
         - caddy_data:/data
       depends_on: [web, socket]
   ```
   Add `caddy_data:` under `volumes:`, and remove the `ports` lines from `web` and `socket`.
4. Update `.env`:
   ```env
   DOMAIN=pulse.example.com
   NEXT_PUBLIC_APP_URL=https://pulse.example.com
   NEXT_PUBLIC_SOCKET_URL=https://pulse.example.com
   ```
5. Security group: open 80 and 443, close 3000 and 3001.
6. Update OAuth callbacks:
   - GitHub: `https://pulse.example.com/api/auth/callback/github`
   - Google (now possible): authorized origin `https://pulse.example.com`, redirect URI `https://pulse.example.com/api/auth/callback/google`; fill in `AUTH_GOOGLE_ID` and `AUTH_GOOGLE_SECRET`.
7. Rebuild and restart (the `NEXT_PUBLIC_*` values changed):
   ```bash
   docker compose -f docker-compose.prod.yml build
   docker compose -f docker-compose.prod.yml up -d
   ```

## 14. Troubleshooting

| Symptom | Likely cause |
|---|---|
| Login redirects or callback errors | `AUTH_URL` / `AUTH_TRUST_HOST` missing, or OAuth callback URL doesn't match |
| Live updates don't connect | `NEXT_PUBLIC_SOCKET_URL` wrong at build time (rebuild), or port 3001 blocked |
| Build killed | Out of memory: use a larger instance or add swap (Section 5) |
| `prisma migrate deploy` can't connect | Wrong `DATABASE_URL` host (must be `postgres`) or password mismatch with `POSTGRES_PASSWORD` |
| Worker not processing | Check `logs worker`; confirm `REDIS_HOST=redis` |
| Caddy has no certificate | DNS not pointing at the instance IP yet, or ports 80/443 closed |
| Emails not sent | SendGrid sender not verified, or invalid API key |

## 15. Moving to managed services later (optional)

- **RDS PostgreSQL:** private subnet, allow 5432 only from the EC2 security group; set `DATABASE_URL` to the RDS endpoint; remove the `postgres` service.
- **ElastiCache Redis:** same VPC; choose a cluster without in-transit encryption, because `src/lib/redis.ts` only sets host and port (no TLS or password); set `REDIS_HOST`; remove the `redis` service.
