# Troubleshooting

This is the list of problems I hit (or expect to hit) while running the Flask + MySQL stack with
Docker. Each entry says what the error looks like, what usually causes it, the commands I run to
confirm the cause, and how I fix it.

The commands assume the **Docker Compose** workflow from the project root unless a section says
otherwise. For the **manual** workflow (`scripts/run-container.sh`) the names are different:

| Thing | Compose workflow | Manual workflow |
|---|---|---|
| Flask container | `flask-mysql-app-flask-1` (`docker compose exec flask`) | `flask-app` |
| MySQL container | `flask-mysql-app-mysql-1` (`docker compose exec mysql`) | `mysql-db` |
| Network | `flask-mysql-app_app-network` | `flask-net` |
| MySQL volume | `flask-mysql-app_mysql_data` | `flask-mysql-data` |

Only ever run **one** workflow at a time. Both publish port 5000 on the host.

---

## 1. First three commands

Before reading the whole page, run these from the project root. They answer most questions
within a minute.

```bash
# 1. What state are the containers in? (Up / Exited / Restarting / healthy / unhealthy)
docker compose ps

# 2. What did the containers say before they failed?
docker compose logs --tail=80

# 3. What does Compose actually think the configuration is, after .env substitution?
docker compose config
```

> `docker compose config` prints your substituted passwords. Do not paste its whole output into
> a public issue or chat. Share only the lines you need.

---

## 2. Summary table

| # | Error or symptom | Possible cause | How to diagnose | Solution |
|---|---|---|---|---|
| 1 | `Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?` | Docker service is stopped, crashed, or failed at boot | `sudo systemctl status docker` | Start and enable it: `sudo systemctl enable --now docker`. If it fails, read `sudo journalctl -u docker -n 50 --no-pager`. |
| 2 | `permission denied while trying to connect to the Docker daemon socket` | Your user is not in the `docker` group, or the group change is not active in this SSH session yet | `id` and `groups` (look for `docker`) | Log out and back in after running the installer (or run `newgrp docker`). See [issue 2](#issue-2-permission-denied) for the alternative and the security warning. |
| 3 | `failed to solve ... did not complete successfully`, `COPY failed: file not found`, `No matching distribution found` | Building from the wrong directory, a missing file, a typo in a pinned version, or no network access to PyPI | Run `docker build -t flask-mysql-app:1.0.0 .` by hand and read the first error line | Build from the project root (`bash scripts/build-image.sh` does this for you), confirm `app.py`, `requirements.txt` and `templates/index.html` exist, check that the pinned versions exist on PyPI. |
| 4 | `Bind for 0.0.0.0:5000 failed: port is already allocated` or `address already in use` | Another container, the other workflow, or a host process already listens on port 5000 | `sudo ss -lntp \| grep :5000` and `docker ps --format 'table {{.Names}}\t{{.Ports}}'` | Stop the other process/container, or set `APP_PORT=5001` in `.env` and bring the stack up again. |
| 5 | Container exits immediately after `up` or `docker run` (`Exited (1)` in `docker ps -a`) | MySQL started without a required password variable, the app failed to start, or the command is wrong | `docker compose ps -a` then `docker compose logs --tail=80` (or `docker logs <name>`) | Read the last lines of the log: they name the missing variable or the Python traceback. Fix the cause in `.env` / code, then `docker compose up -d`. |
| 6 | Page returns HTTP 500, logs show `Can't connect to MySQL server on 'mysql'` or `Temporary failure in name resolution` | `MYSQL_HOST` is `localhost`/wrong name, containers are on different networks, or MySQL is still starting | `docker compose ps` (is MySQL `healthy`?) and `docker compose exec flask python -c "import socket; print(socket.gethostbyname('mysql'))"` | Use `MYSQL_HOST=mysql` (Compose) or `mysql-db` (manual), keep both services on the same user-defined network, wait for the MySQL health check to pass. |
| 7 | `Access denied for user 'appuser'@'172.x.x.x' (using password: YES)` (error 1045) | The password/user in `.env` no longer matches what MySQL was initialised with | `docker compose exec mysql mysql -u root -p -e "SELECT user, host FROM mysql.user;"` | Restore the original value in `.env`, or (destructive, loses data) reset the volume with `docker compose down -v` and `up -d`. See [issue 7](#issue-7-mysql-authentication-failure). |
| 8 | `Unknown database 'appdb'` or `Table 'appdb.messages' doesn't exist` | Database name in `.env` differs from the one the volume was initialised with; table not created yet because no request reached `/` or `/submit` | `docker compose exec mysql mysql -u root -p -e "SHOW DATABASES;"` | Use the same `MYSQL_DB` consistently. Open `/` once so `ensure_db()` creates `messages`, then check with `SHOW TABLES FROM appdb;`. |
| 9 | `network flask-net not found`, `network ... already exists`, or DNS name does not resolve | Network was removed while a container still referenced it, or a service is attached to the default `bridge` network instead | `docker network ls` and `docker network inspect flask-mysql-app_app-network` (or `flask-net`) | Recreate/attach with `docker network connect`, or let Compose recreate its network (`docker compose down` then `up -d`). Never rely on the default `bridge` network for name resolution. |
| 10 | `set MYSQL_ROOT_PASSWORD in .env`, `variable is not set. Defaulting to a blank string`, or `[fail] MYSQL_PASSWORD is not set` | No `.env` file, wrong directory, or variable name typo | `ls -la .env` and `docker compose config` | `cp .env.example .env` in the project root and fill in every placeholder. Compose only reads `.env` from the directory that contains `docker-compose.yml`. |
| 11 | `denied: requested access to the resource is denied` or `unauthorized: authentication required` on `docker push` | Not logged in, wrong image name, or the tag does not start with your Docker Hub username and repository | `docker info` (look for `Username`) and `docker images` | `docker login`, then tag/push as `<dockerhub-user>/<repo>:<tag>` (or rebuild with `IMAGE_NAME=<user>/<repo>`). Use an access token, never a password in a file. |
| 12 | Container shows `Restarting` again and again | App crashes on start, MySQL is killed by the OOM killer (small EC2 instance), or credentials are wrong | `docker compose ps`, `docker compose logs --tail=100 <service>`, `free -m`, `dmesg \| grep -i -E 'oom\|killed'` | Fix the underlying error first. On a 1 GB instance MySQL 8 needs swap or a bigger instance (`t3.small` or larger). |
| 13 | Messages disappear after a restart, or after `down` | `docker compose down -v` was used, a manual container was started without `-v`, or a different project name created a different volume | `docker volume ls` and `docker inspect "$(docker compose ps -q mysql)" --format '{{json .Mounts}}'` | Keep `-v` away from `down` unless you mean it. Back up with `mysqldump` before destructive actions. See [issue 13](#issue-13-mysql-data-disappearing). |
| 14 | Flask logs show `ModuleNotFoundError: No module named 'app'`, `Failed to find attribute 'app' in 'app'`, or `Worker failed to boot` | Gunicorn started from the wrong working directory, `app.py` not copied into the image, or a syntax/import error in the app | `docker compose logs flask` and `docker run --rm flask-mysql-app:1.0.0 gunicorn --check-config app:app` | Rebuild the image so the current code is inside (`docker compose up -d --build`), make sure the Dockerfile runs from `/app`, and fix any import error shown in the log. |

The detailed notes below go deeper on each row.

---

## 3. Details

### Issue 1: Docker daemon not running

```text
Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?
```

**What it means.** The `docker` command is a client. It talks to the Dockerd daemon over
`/var/run/docker.sock`. If the daemon is not running, every command fails with this message, even
`docker ps`.

**Diagnose.**

```bash
sudo systemctl status docker --no-pager
sudo journalctl -u docker -n 50 --no-pager
```

**Fix.**

```bash
sudo systemctl enable --now docker
docker info
```

If the service refuses to start, the journal usually says why: a bad entry in
`/etc/docker/daemon.json`, a corrupt `docker.list` apt source, or a full disk (`df -h`).

---

### Issue 2: Permission denied

```text
permission denied while trying to connect to the Docker daemon socket at unix:///var/run/docker.sock
```

**Why it happens.** The socket is owned by `root:docker` with mode `660`. A normal user can only
use it through the `docker` group. `scripts/install-docker.sh` adds the login user (the one who
ran `sudo`) to the group, but group membership is only picked up by **new login sessions**.

**Diagnose.**

```bash
id
groups
ls -l /var/run/docker.sock
```

**Fix.** Log out of the SSH session and log in again, or start a new session with the group
applied immediately:

```bash
newgrp docker
docker ps
```

If you prefer not to touch groups, run Docker commands with `sudo`:

```bash
sudo docker compose up -d
```

**Security note.** Being in the `docker` group is effectively root on the host: a member can run
`docker run --rm -v /:/host alpine chroot /host sh` and get a root shell. Only add people you
would trust with `sudo`. The installer supports `sudo SKIP_DOCKER_GROUP=1 bash scripts/install-docker.sh`
if you would rather keep using `sudo docker ...` on a shared machine.

---

### Issue 3: Docker image build failure

Typical endings of a failed build:

```text
ERROR: failed to solve: process "/bin/sh -c pip install --no-cache-dir -r requirements.txt" did not complete successfully: exit code: 1
```

```text
COPY failed: file not found in build context or excluded by .dockerignore: stat templates: file does not exist
```

**Possible causes.**

- Running `docker build` from outside the project root, so the build context does not contain
  `app.py` or `templates/`.
- A file listed in `.dockerignore` that the Dockerfile actually needs.
- A pinned package version that does not exist for the image's Python version, or no outbound
  network access to PyPI (corporate proxy, exhausted disk, DNS failure on EC2).
- A transient "TLS handshake timeout" pulling `python:3.13-slim` or `mysql:8.0`.

**Diagnose.**

```bash
# Reproduce with full output; the first ERROR line is the real one
docker build --progress=plain -t flask-mysql-app:1.0.0 .

# Are the required files in the project root?
ls -l app.py requirements.txt templates/index.html Dockerfile

# Is there space and network?
df -h
docker run --rm python:3.13-slim python -c "import urllib.request; print(urllib.request.urlopen('https://pypi.org/simple/flask/', timeout=10).status)"
```

**Fix.**

- Build through `bash scripts/build-image.sh` (it resolves paths from its own location, so it
  works from any directory) or `docker compose build`.
- Do not add `app.py`, `requirements.txt` or `templates/` to `.dockerignore`.
- Retry once for transient network errors. If it consistently fails at `pip install`, read the
  first error: "No matching distribution found for X==Y" means the pin is wrong; a DNS error
  means the instance cannot reach `pypi.org`.

---

### Issue 4: Port already allocated

```text
docker: Error response from daemon: driver failed programming external connectivity on endpoint flask-app:
Bind for 0.0.0.0:5000 failed: port is already allocated.
```

**Possible causes.**

- The Compose stack is still running while you try `scripts/run-container.sh` (or the other way
  round). Both use host port 5000.
- An old container from an earlier attempt is still running.
- Something else on the host listens on port 5000.

**Diagnose.**

```bash
sudo ss -lntp | grep ':5000'
docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Ports}}'
```

`ss` shows the process holding the port; `docker ps` shows whether it is a container.

**Fix.** Stop whatever holds the port, or move this project to another host port:

```bash
# Option A: stop the other container
docker stop <container-name>

# Option B: change the published port in .env, then recreate the Flask container
#   APP_PORT=5001
docker compose up -d
```

The container port never changes (it is always 5000); only the host side changes. If you change
`APP_PORT` on EC2, allow the new port in the security group as well.

---

### Issue 5: Container exits immediately

`docker compose ps` shows nothing running (or `docker ps -a` shows `Exited (1)` / `Exited (2)`).

**Possible causes.**

- MySQL started without `MYSQL_ROOT_PASSWORD` (the official image refuses to start).
- Flask/Gunicorn failed to boot (import error, wrong module name, missing file in the image).
- A typo in a command overrides the image's `CMD`.
- Running `docker run` on the Flask image without the `MYSQL_*` variables: the app still boots
  (health passes) but requests fail; if it exited, it is usually the command or a crash.

**Diagnose.**

```bash
docker compose ps -a
docker compose logs --tail=80 mysql
docker compose logs --tail=80 flask

# Exit code and error message straight from Docker
docker inspect "$(docker compose ps -aq mysql)" --format '{{.State.Status}} exit={{.State.ExitCode}} error={{.State.Error}}'
```

For the manual workflow replace the inspect part with `docker inspect mysql-db --format '{{.State.Status}} exit={{.State.ExitCode}}'`.

**Fix.** The last log lines usually name the cause. Common ones:

- `Database is uninitialized and password option is not specified` -> `.env` is missing `MYSQL_ROOT_PASSWORD` or the variable name is misspelled.
- `ModuleNotFoundError` -> the image does not contain the code; rebuild it.
- `Access denied for user` -> see [issue 7](#issue-7-mysql-authentication-failure).

---

### Issue 6: Flask cannot connect to MySQL

In the browser you get a generic HTTP 500. In the logs the traceback ends with one of:

```text
pymysql.err.OperationalError: (2003, "Can't connect to MySQL server on 'mysql' ([Errno -2] Name or service not known)")
```

```text
pymysql.err.OperationalError: (2003, "Can't connect to MySQL server on 'mysql' ([Errno 111] Connection refused)")
```

**Possible causes.**

1. `MYSQL_HOST` is `localhost` or `127.0.0.1`. Inside the Flask container that is the Flask
   container itself, not MySQL.
2. The containers are not on the same user-defined network, so Docker's embedded DNS cannot
   resolve the name.
3. MySQL is still initialising (first start can take 30-60 s). Connection refused during that
   window is expected; Compose's `depends_on: condition: service_healthy` is meant to prevent
   Flask from starting before it is ready.
4. The manual workflow used the wrong name: it must be `mysql-db`, the container name passed to
   `--name`, because there is no Compose service name there.

**Diagnose.**

```bash
# Are both services running and healthy?
docker compose ps

# Can the Flask container resolve and reach MySQL? (Compose DNS name is the service name)
docker compose exec flask python -c "import socket; print(socket.gethostbyname('mysql'))"
docker compose exec flask python -c "import socket; s=socket.create_connection(('mysql',3306),3); print('3306 reachable'); s.close()"

# Is MySQL really healthy from its own point of view?
docker compose exec mysql mysqladmin ping -h 127.0.0.1 -u root -p
```

For the manual workflow, use `docker exec flask-app python -c "import socket; print(socket.gethostbyname('mysql-db'))"`.

**Fix.**

- Compose: `MYSQL_HOST` must be `mysql` (it is already set in `docker-compose.yml`).
- Manual: `scripts/run-container.sh` sets `MYSQL_HOST=${MYSQL_CONTAINER}` (default `mysql-db`).
- If DNS fails, confirm both containers are attached to the same network:
  `docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' flask-mysql-app-flask-1`.
- `Connection refused` that never goes away means MySQL is not actually up: check
  `docker compose logs mysql`.

---

### Issue 7: MySQL authentication failure

```text
pymysql.err.OperationalError: (1045, "Access denied for user 'appuser'@'172.18.0.3' (using password: YES)")
```

**Why it happens.** The official MySQL image runs its initialisation scripts **only on the first
start with an empty data directory**. At that moment it creates the database, the user and the
password from `MYSQL_DATABASE`, `MYSQL_USER` and `MYSQL_PASSWORD`. After that, those environment
variables are ignored. If you edit `.env` afterwards (for example you change `MYSQL_PASSWORD`),
the MySQL server still has the old password while Flask sends the new one.

The same applies to the manual workflow: `scripts/run-container.sh` creates the `mysql-db`
container once and reuses it on later runs, so its credentials stay whatever they were on first
creation.

**Diagnose.**

```bash
# Which users exist, and for which hosts? (the '%' entry is the one Flask uses)
docker compose exec mysql mysql -u root -p -e "SELECT user, host, plugin FROM mysql.user;"

# Does the password in .env actually work when used directly?
docker compose exec mysql sh -c 'mysql -u "$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE" -e "SELECT 1;"'
```

If the second command also fails with 1045, the password is wrong for the existing user.

**Fix (choose one).**

1. **Restore the old values** in `.env` (if you know them). No data is lost.
2. **Reset the database volume** (destructive: every stored message is deleted):

   ```bash
   docker compose down -v      # -v deletes the MySQL volume
   docker compose up -d        # re-initialises with the current .env values
   ```

   For the manual workflow: remove the containers and the volume with
   `docker rm -f flask-app mysql-db && docker volume rm flask-mysql-data`, then rerun
   `bash scripts/run-container.sh`.
3. **Change the password inside MySQL** without deleting data (advanced):

   ```bash
   docker compose exec mysql mysql -u root -p
   # inside the mysql> prompt:
   # ALTER USER 'appuser'@'%' IDENTIFIED BY 'the-new-password-from-.env';
   # FLUSH PRIVILEGES;
   ```

   Then recreate Flask so its container gets the new `.env` value: `docker compose up -d`
   (a plain `docker compose restart flask` keeps the old environment variables).

**Related error: `cryptography is required for sha256_password or caching_sha2_password`.** MySQL 8
uses `caching_sha2_password` by default. PyMySQL needs the `cryptography` package to talk to it
without TLS. It is pinned in `requirements.txt`; if the image was built before it was added,
rebuild with `docker compose up -d --build`.

---

### Issue 8: Database not initialized

Typical errors:

```text
pymysql.err.OperationalError: (1049, "Unknown database 'appdb'")
```

```text
pymysql.err.ProgrammingError: (1146, "Table 'appdb.messages' doesn't exist")
```

**What is happening.**

- The MySQL image creates `MYSQL_DATABASE` only on first initialisation of the data directory.
  If the volume was first created with a different database name, the new name does not exist.
- The `messages` table is **not** created by SQL scripts. `app.py` creates it lazily in
  `init_db()` (called by `ensure_db()`) the first time `/` or `/submit` is handled. On a brand-new
  database, `SHOW TABLES` is empty until the first page load or message submit.

**Diagnose.**

```bash
docker compose exec mysql mysql -u root -p -e "SHOW DATABASES;"
docker compose logs mysql | tail -n 40       # look for "MySQL init process done" / errors
curl -s http://localhost:5000/health          # app-level health, does not touch the DB
curl -s -o /dev/null -w '%{http_code}\n' http://localhost:5000/   # triggers ensure_db(); expect 200
docker compose exec mysql mysql -u root -p -e "SHOW TABLES FROM appdb; DESCRIBE appdb.messages;"
```

**Fix.**

- Make sure `.env` has the database name the app expects (`MYSQL_DB=appdb` by default) and that
  the volume was initialised with the same value. If not, either rename in `.env` or reset the
  volume with `docker compose down -v` (destructive).
- If the database exists but the table does not: load `/` (or submit a message) once. If it
  still fails, the app log shows the permission error: the `MYSQL_USER` needs privileges on that
  database. The official image grants `ALL` on `MYSQL_DATABASE` to `MYSQL_USER` at init time.

---

### Issue 9: Docker network problems

Symptoms:

```text
Error response from daemon: network flask-net not found
Error response from daemon: network with name flask-net already exists
socket.gaierror: [Errno -2] Name or service not known
```

**Why it happens.**

- Docker's built-in DNS (which resolves container names and Compose service names) only works on
  **user-defined** bridges. The default `bridge` network has no name resolution.
- A network cannot be removed while a container is still attached to it.
- Compose creates its own network named `<project>_<network>`, here
  `flask-mysql-app_app-network`, while the manual script creates `flask-net`. They are not the
  same network, which is fine as long as each workflow uses its own consistently.

**Diagnose.**

```bash
docker network ls
docker network inspect flask-net --format '{{range .Containers}}{{.Name}} {{end}}'
docker network inspect flask-mysql-app_app-network --format '{{range .Containers}}{{.Name}} {{end}}'

# What networks is a running container attached to?
docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' flask-app
```

**Fix.**

```bash
# Attach an existing container to the network it is missing from
docker network connect flask-net mysql-db

# Let Compose rebuild its own network (containers are removed, data volume is kept)
docker compose down
docker compose up -d
```

Check `docker-compose.yml`: both services list `app-network`, and `run-container.sh` passes
`--network flask-net` to both containers.

---

### Issue 10: Missing environment variables

Symptoms:

```text
error while interpolating services.mysql.environment.MYSQL_ROOT_PASSWORD: required variable
MYSQL_ROOT_PASSWORD is missing a value: set MYSQL_ROOT_PASSWORD in .env
```

```text
error while interpolating services.flask.environment.MYSQL_PASSWORD: required variable
MYSQL_PASSWORD is missing a value: set MYSQL_PASSWORD in .env
```

```text
[fail] MYSQL_PASSWORD is not set in /home/ubuntu/devops-portfolio/01-docker/.env
```

**Why.** `docker-compose.yml` uses `${VAR:?message}` for every required variable. That makes
Compose stop with the message you see instead of starting a database with an empty password.
`.env.example` holds placeholders only; you must copy it to `.env` and fill in real values.

**Diagnose.**

```bash
ls -la .env
grep -c '^[A-Z_]*=' .env
docker compose config          # shows the substituted values (contains secrets!)
```

Check that you are in the directory that contains `docker-compose.yml`. Compose reads `.env`
from that directory only. `scripts/run-container.sh` reads `.env` from the project root
regardless of where you call it from.

**Fix.**

```bash
cp .env.example .env
# edit .env, replace every replace_with_a_strong_* value
bash scripts/run-container.sh   # refuses to start while placeholders are still present
docker compose up -d
```

Keep `.env` out of Git. `.gitignore` already excludes `.env` and `.env.*` (except
`.env.example`). Check what would be committed with `git status --short` before adding files.

---

### Issue 11: DockerHub push failure

```text
denied: requested access to the resource is denied
```

```text
unauthorized: authentication required
```

**Possible causes.**

- Not logged in, or the login expired.
- The local image name is not `<dockerhub-username>/<repository>:<tag>`. Docker Hub rejects
  pushes to names you do not own.
- The repository was created with a different name or under another account.
- Using the account password instead of an access token (Docker Hub requires a personal access
  token for CLI login).

**Diagnose.**

```bash
docker info | grep -i -E 'username|registry'
docker images
docker logout
```

**Fix.**

```bash
# 1. Log in with a Docker Hub personal access token (read+write scope). No secrets in files.
docker login -u <dockerhub-username>

# 2. Build/tag with your namespace
IMAGE_NAME=<dockerhub-username>/flask-mysql-app IMAGE_TAG=1.0.0 bash scripts/build-image.sh
#   or: docker tag flask-mysql-app:1.0.0 <dockerhub-username>/flask-mysql-app:1.0.0

# 3. Push
docker push <dockerhub-username>/flask-mysql-app:1.0.0

# 4. On another machine: pull the image
docker pull <dockerhub-username>/flask-mysql-app:1.0.0
```

To run the pulled image with Compose on that second machine, copy the project files
(`docker-compose.yml`, `.env`, `Dockerfile`, `app.py`, `requirements.txt`, `templates/`),
set `IMAGE_NAME=<dockerhub-username>/flask-mysql-app` and `IMAGE_TAG=1.0.0` in `.env`, then:

```bash
docker compose pull            # fetch the published image instead of building it
docker compose up -d --no-build
```

`--no-build` is what stops Compose from trying to build from source on that machine.

Never put the token or password into `.env`, a script, or `docker-compose.yml`. Docker stores
the login in `~/.docker/config.json`; keep that file out of any commit as well.

---

### Issue 12: Containers repeatedly restarting

`docker compose ps` shows `Restarting (1) 4 seconds ago` or `Restarting (2)`.

**Why it happens.** Both services use `restart: unless-stopped`. When a container's process
exits, Docker starts it again. If the cause is deterministic (bad variable, crash, OOM), you get
a loop.

**Diagnose.**

```bash
docker compose ps
docker compose logs --tail=100 flask
docker compose logs --tail=100 mysql

# Was the container killed by the kernel for using too much memory?
docker inspect "$(docker compose ps -aq mysql)" --format 'OOMKilled={{.State.OOMKilled}} restarts={{.RestartCount}} exit={{.State.ExitCode}}'
free -m
dmesg | grep -i -E 'oom|killed process' | tail -n 10
```

If the exit code is `137` or `OOMKilled=true`, it was the OOM killer. MySQL 8 normally needs
more than the ~900 MB available on a `t2.micro`/`t3.micro`. Either use a larger instance
(`t3.small` or more), add swap, or lower MySQL memory with the `MYSQL_INNODB_BUFFER_POOL_SIZE`
option added to the memory settings. A 2 GB swap file is a cheap workaround for a lab account:

```bash
sudo fallocate -l 2G /swapfile && sudo chmod 600 /swapfile
sudo mkswap /swapfile && sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
```

**Stop the loop to debug calmly.** Run a one-off shell in a fresh container without restart
policy:

```bash
docker compose run --rm --no-deps flask sh
docker compose run --rm --no-deps flask gunicorn --check-config app:app
```

`--no-deps` avoids starting MySQL; `--rm` removes the test container when you exit.

---

### Issue 13: MySQL data disappearing

**Symptom.** Messages that were stored before are gone after some Docker command.

**Possible causes.**

- `docker compose down -v` was run. The `-v` flag deletes named volumes declared in the Compose
  file. This is the most common cause.
- `docker volume rm` / `docker volume prune` was run.
- The manual workflow used `docker run` without `-v flask-mysql-data:/var/lib/mysql`.
- The app was run with a MySQL container that had no volume at all, so data only ever existed in
  the container's writable layer and vanished with `docker rm`.

**Diagnose.**

```bash
docker volume ls
docker inspect "$(docker compose ps -q mysql)" --format '{{json .Mounts}}'   # Source should be a volume path
docker inspect flask-mysql-data --format '{{.Mountpoint}}'                    # manual workflow
```

**Fix / prevention.**

- Use `docker compose down` (no `-v`) when you only want to stop the stack. Data stays in
  `flask-mysql-app_mysql_data`.
- Treat `docker compose down -v` and `bash scripts/cleanup.sh --volumes` as "destroy the
  database". The cleanup script asks for confirmation unless `--yes` is passed.
- Back up before anything risky:

  ```bash
  # Dump the app database to a file on the host
  docker compose exec -T mysql sh -c 'exec mysqldump -u root -p"$MYSQL_ROOT_PASSWORD" "$MYSQL_DATABASE"' > backup-$(date +%F).sql

  # Restore it into a running stack
  docker compose exec -T mysql sh -c 'exec mysql -u root -p"$MYSQL_ROOT_PASSWORD" "$MYSQL_DATABASE"' < backup-2026-12-30.sql
  ```

  The backup file contains your data. Do not commit it; `*.sql` is not in `.gitignore` by
  default, so keep backups outside the repository.

---

### Issue 14: Gunicorn application startup failure

Symptoms in `docker compose logs flask` or `docker logs flask-app`:

```text
[ERROR] Exception in worker process
ModuleNotFoundError: No module named 'app'
```

```text
[ERROR] Failed to find attribute 'app' in 'app'.
```

```text
[ERROR] Reason: Worker failed to boot.
```

**What the command means.** The image starts Gunicorn with `app:app`: the module `app.py` in the
current working directory (`/app`), and the Flask object called `app` inside it. If the working
directory, the file, or the variable name is wrong, every worker fails and the container exits.

**Diagnose.**

```bash
docker compose logs flask --tail=80

# Does the image contain what we think it contains?
docker run --rm flask-mysql-app:1.0.0 sh -c 'pwd && ls -la && ls -la templates'

# Check the config without binding a port
docker run --rm flask-mysql-app:1.0.0 gunicorn --check-config app:app

# Import the module directly for a full Python traceback
docker run --rm flask-mysql-app:1.0.0 python -c "import app; print(app.app)"
```

If the import succeeds but the container is still unhealthy, inspect the health check itself:

```bash
docker inspect "$(docker compose ps -q flask)" --format '{{json .State.Health}}'
```

**Fix.**

- Rebuild after code changes: `docker compose up -d --build`. A plain `docker compose up -d`
  reuses the old image if it already exists.
- Keep the Dockerfile's `WORKDIR /app` and `COPY app.py ./` / `COPY templates ./templates`.
- Do not rename the `app = Flask(__name__)` variable in `app.py`; the Gunicorn target `app:app`
  depends on it.
- A syntax error introduced in `app.py` shows up as an import traceback in the last log lines;
  fixing it (and rebuilding) is the only cure.

---

## 4. Debugging toolkit

Commands I keep coming back to, grouped by what question they answer.

### Container state and logs

```bash
docker compose ps -a                          # status + health of the Compose services
docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
docker compose logs --tail=80 flask           # last 80 lines of one service
docker compose logs -f --tail=20              # follow all services (Ctrl+C to stop following)
docker logs -f flask-app                      # manual workflow
docker logs --timestamps mysql-db | tail -n 50

docker inspect "$(docker compose ps -q flask)" --format 'health={{.State.Health.Status}} restarts={{.RestartCount}} oom={{.State.OOMKilled}} exit={{.State.ExitCode}}'
docker inspect "$(docker compose ps -q flask)" --format '{{json .State.Health}}'   # last probe output
docker stats --no-stream                      # live CPU/memory per container (Ctrl+C stops after one line)
timeout 5 docker events --since 30m | tail -n 40   # recent start/die/health events
```

### Inside the containers

```bash
docker compose exec flask sh                                   # shell inside the running Flask container
docker compose exec flask python -c "import socket; print(socket.gethostbyname('mysql'))"
docker compose exec flask sh -c 'wget -qO- http://127.0.0.1:5000/health || true'   # slim has no curl; python instead:
docker compose exec flask python -c "import urllib.request as u; print(u.urlopen('http://127.0.0.1:5000/health').read().decode())"

docker compose exec mysql mysql -u root -p                     # MySQL CLI as root
docker compose exec mysql sh -c 'mysql -u "$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE" -e "SELECT * FROM messages ORDER BY id DESC LIMIT 10;"'
docker compose exec mysql sh -c 'mysql -u "$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE" -e "SHOW TABLES; DESCRIBE messages;"'
docker compose exec mysql mysqladmin ping -h 127.0.0.1 -u root -p

# Manual workflow equivalents
docker exec -it flask-app sh
docker exec -it mysql-db mysql -u root -p
docker exec flask-app python -c "import socket; print(socket.gethostbyname('mysql-db'))"
```

`docker exec` runs a new process inside an already-running container. It is the fastest way to
check what the container sees (its DNS, its files, its database) without leaving the host. It
cannot be used on a stopped container; use `docker compose run --rm flask sh` for that.

### Environment and configuration

```bash
docker compose config                                        # fully substituted Compose model (secrets!)
docker compose config --services                             # list services
docker compose config --volumes                              # list volumes
docker inspect "$(docker compose ps -q flask)" --format '{{range .Config.Env}}{{println .}}{{end}}' | grep '^MYSQL_'
```

### Ports, processes, disk

```bash
sudo ss -lntp | grep -E ':(5000|3306)\b'      # who listens on the app port / whether 3306 is published
docker port flask-app                          # 5000/tcp -> 0.0.0.0:5000 (manual)
docker port "$(docker compose ps -q flask)"
df -h /var/lib/docker
docker system df                               # space used by images, containers, volumes, build cache
free -m
```

### Just the HTTP endpoints

```bash
curl -i http://localhost:5000/health           # expect {"status":"ok"}
curl -s -o /dev/null -w '%{http_code}\n' http://localhost:5000/        # expect 200
curl -i -X POST -d 'new_message=hello from curl' http://localhost:5000/submit   # expect {"message":"hello from curl"}
curl -i http://localhost:5000/health           # on EC2, swap localhost for the public IP: http://<EC2_PUBLIC_IP>:5000/health
```

### Drive-by checks

```bash
# Does the .env file have CRLF line endings? (would break naive parsing; the scripts handle CRLF)
file .env

# Which files would Git see? Make sure .env is NOT listed
git status --short --ignored
```

If none of the above explains the problem, clean up only this project and start fresh. Note that
this keeps the database data:

```bash
bash scripts/cleanup.sh          # removes this project's containers, network, Compose stack; keeps volumes and image
docker compose up -d --build
```

To start from a completely empty database as well (all messages lost):

```bash
bash scripts/cleanup.sh --volumes --images
docker compose up -d --build
```
