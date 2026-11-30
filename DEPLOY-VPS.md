# Production hosting — shared frontend VPS

| | |
| --- | --- |
| Server | Azure VM `20.70.145.43` (Ubuntu 24.04, 2 vCPU / 4 GB + 2 GB swap) |
| Sites | **www.ssswheels.com.au** (this repo, [sss_wheels_frontend_static](https://github.com/Nova-Coorp/sss_wheels_frontend_static)) · **www.ssstyres.com.au** ([sss_tyres_frontend_static](https://github.com/Nova-Coorp/sss_tyres_frontend_static)) — swapped 2026-11-30; each bare domain redirects to its `www` |
| Old names | Repos renamed 2026-11-30 from `ssstyres-frontend-main` / `nova_informative_website_main`. The Docker images, deploy users and `/opt` folders keep the old names on purpose. |
| In front | Cloudflare (proxied) for both domains |
| Host setup | [deploy/vps/](deploy/vps/) — `bootstrap.sh` + nginx config, applied 2026-11-30 |

```
Visitor ─▶ Cloudflare edge (cache, DDoS, TLS) ─▶ ufw: Cloudflare IPs only ─▶ nginx :443/:80
            └─ micro-cache + rate limits ─▶ app container on 127.0.0.1
                 www.ssswheels.com.au → :3100  (Next.js server, this repo)
                 www.ssstyres.com.au  → :8080  (static site in nginx, Nova repo)
```

## How a deploy works

Push to `main` (or **Actions → Deploy to VPS → Run workflow**). [deploy-vps.yml](.github/workflows/deploy-vps.yml):

1. Builds the Docker image on GitHub and pushes `ghcr.io/nova-coorp/ssstyres-frontend-main:<sha>`.
2. SSHes in as `ssstyres-deploy` (secrets in the `production` environment) and copies [docker-compose.prod.yml](docker-compose.prod.yml). It writes `app.env` from the GitHub Secrets (`RESEND_API_KEY`, `LEAD_TO_EMAIL`, `LEAD_FROM_EMAIL`, plus `SITE_URL`), then pulls the image and swaps the container.
3. Health-checks the container. If it fails, it rolls back to the previous image and the run fails.

While the container swaps, nginx keeps serving its cached pages, so visitors don't see errors. The Nova repo's own `deploy.yml` deploys www.ssstyres.com.au the same way, as `nova-informative-deploy` into `/opt/nova-informative`.

### GitHub settings (already set)

| Repo | Name | Kind / where | Value |
| --- | --- | --- | --- |
| sss_wheels_frontend_static | `VPS_HOST` `VPS_USERNAME` `VPS_SSH_KEY` | secrets, env `production` | `20.70.145.43`, `ssstyres-deploy`, key |
| sss_wheels_frontend_static | `RESEND_API_KEY` `LEAD_TO_EMAIL` `LEAD_FROM_EMAIL` | repo secrets | (pre-existing) |
| sss_wheels_frontend_static | `SITE_URL` | repo variable | `https://www.ssswheels.com.au` |
| sss_tyres_frontend_static | `VPS_HOST` `VPS_USERNAME` `VPS_SSH_KEY` `VPS_APP_PATH` | repo secrets | `20.70.145.43`, `nova-informative-deploy`, key, `/opt/nova-informative` |

The private deploy keys exist only in those secrets (and in `~/.ssh/ssstyres_deploy` and `~/.ssh/nova_informative_deploy` on the laptop that created them). The public halves are in [deploy/vps/keys/](deploy/vps/keys/).

## Why it's fast and survives traffic spikes

Most of the capacity comes from Cloudflare caching at the edge (settings below). The origin is built to cope even when much of the traffic misses that cache:

- **nginx micro-cache.** Pages are cached 1 minute and refreshed in the background. Hashed JS/CSS are kept 30 days, optimized images 7 days. Each app therefore sees about one request per page per minute, however many visitors there are. `private`/`no-store` responses and form POSTs are never cached. The `X-Cache-Status` response header shows HIT/MISS.
- **Stale-on-error.** If an app is restarting or failing, nginx serves the last good copy rather than an error.
- **Rate limits** (per real visitor IP): 50 req/s with a burst of 200, at most 50 connections, and **10 form posts/minute** (protects the Resend quota from form floods). Over the limit returns 429.
- **Tuning:** 8k connections per worker, kernel backlog and port tuning, BBR congestion control, gzip, and keep-alive connections to the apps.
- **Hardening:**
  - ports 80/443 accept **Cloudflare IPs only** (ufw, refreshed weekly by `cloudflare-ip-sync.timer`)
  - unknown host names get no response
  - fail2ban on SSH
  - automatic security updates
  - containers listen only on 127.0.0.1, as a non-root user, with log rotation
  - Docker `live-restore`

## Still to do in Azure and Cloudflare (needs your accounts)

1. **Azure portal → VM → Networking → add inbound rules: TCP 80 and TCP 443, Allow.** They are currently blocked at Azure's network level, so Cloudflare can't reach the server yet. (ufw on the VM already limits them to Cloudflare.)
2. **Cloudflare DNS**, both zones, Proxied (orange cloud):
   - Both zones: `A @ 20.70.145.43` and `A www 20.70.145.43`, both proxied (done). Leave `portal.ssswheels.com.au` and other records alone.
3. **Cloudflare SSL/TLS** for each zone:
   - Create the cert: **Origin Server → Create Certificate** (defaults: RSA, `domain` + `*.domain`, 15 years).
   - Install it on the server (block below), or send me the two blocks while I still have access.
   - Set **Overview → mode = Full (strict)** only after the cert is installed. Until then, use **Full**: the server has self-signed placeholders that Full accepts and Full (strict) rejects (error 526).
   - Turn on **Always Use HTTPS**.

   On the VPS, for each domain (`ssstyres.com.au`, `ssswheels.com.au`):
   ```bash
   sudo tee /etc/ssl/cloudflare/DOMAIN.pem   # paste "Origin Certificate", then Ctrl-D
   sudo tee /etc/ssl/cloudflare/DOMAIN.key   # paste "Private Key", then Ctrl-D
   sudo chmod 600 /etc/ssl/cloudflare/DOMAIN.key
   sudo nginx -t && sudo systemctl reload nginx
   ```
4. **Cloudflare caching**, the step that makes millions of visitors cheap. For each zone:
   - **Caching → Cache Rules → Create:** *Hostname equals `www.<domain>`* → **Eligible for cache**. Set **Edge TTL**: *Ignore cache-control header, use this TTL* = **5 minutes**, and **Browser TTL**: *Respect origin*. HTML is then served from Cloudflare's edge, and a deploy shows up within 5 minutes without any purge. The forms still work, because POSTs are never cached.
   - **Speed → Optimization:** turn on **HTTP/3** and **Early Hints**. **Caching → Tiered Cache:** turn on **Smart Tiered Caching**.

## Day to day

```bash
# On the VPS
cd /opt/ssstyres-frontend && docker compose -f docker-compose.prod.yml ps        # this site (www.ssswheels.com.au)
cd /opt/nova-informative   && docker compose -f docker-compose.prod.yml ps        # www.ssstyres.com.au
sudo tail -f /var/log/nginx/ssswheels.access.log     # this site: cache=HIT/MISS per request
docker compose -f docker-compose.prod.yml logs -f web # app logs; form errors: "lead-delivery"
```

- **Rollback:** re-run an older successful *Deploy to VPS* run in the Actions tab. Or put an older `APP_IMAGE=...:<sha>` in `/opt/ssstyres-frontend/.env` and run `docker compose -f docker-compose.prod.yml up -d`.
- **Change a secret** (e.g. a new Resend key): update it in GitHub, then re-run the latest deploy.
- **Change the server setup** (nginx, firewall, a new site): edit [deploy/vps/](deploy/vps/), copy it up with `scp -r deploy/vps <admin>@20.70.145.43:~/frontend-vps`, and run `sudo bash ~/frontend-vps/bootstrap.sh`. It is idempotent and never touches the apps' folders. It describes how to add a site.

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| Cloudflare **522** / timeout | Azure inbound 80/443 not open (item 1 above). |
| Cloudflare **526** | SSL mode is Full (strict) but the origin cert isn't installed yet. Install it (item 3) or use Full for now. |
| Cloudflare **521** | nginx down: `sudo systemctl status nginx`, `sudo nginx -t`. |
| **502** from nginx with no cached copy | The app container is down: `docker compose ... ps` / `logs web`. |
| Run: `Secret VPS_HOST is not set` | Secrets missing from the `production` environment. |
| Run: `ssh: handshake failed` | The deploy key doesn't match `/home/ssstyres-deploy/.ssh/authorized_keys`. bootstrap.sh rewrites that file from `deploy/vps/keys/`. |
| Run: `denied` on `docker pull` | Org **Packages** → `ssstyres-frontend-main` → *Manage Actions access* → add this repo (Read). Or set `GHCR_TOKEN` + `GHCR_USER` secrets. |
| Run: `New container did not answer within 60s` | See the log tail in the run. The previous version was restored. |
| Forms say "call or email us" | Resend secrets missing or wrong (README → *Form delivery*). |
| 429 for real visitors | Rate limits are in `deploy/vps/nginx/conf.d/frontend-common.conf`. Raise them there and re-run the bootstrap. |
