# Architecture

This document explains how the pieces of Project 01 fit together: what runs where, how a request
travels from the browser to MySQL, why the containers can find each other by name, and what
survives a restart. It describes the design as implemented in this directory.

---

## 1. Components at a glance

| Component | What it is | Where it runs | Key facts |
|---|---|---|---|
| Browser | HTML page + JavaScript from `templates/index.html` | Your laptop or phone | Talks HTTP to the EC2 public IP on port 5000 |
| EC2 security group | Virtual firewall in front of the instance | AWS | Inbound TCP 5000 allowed (ideally from your IP only); SSH 22 from your IP; **no** inbound 3306 |
| Flask/Gunicorn container | Application image built from `./Dockerfile` | EC2, inside Docker | `python:3.13-slim` base, runs as unprivileged `appuser`, Gunicorn with 2 workers on port 5000, Docker health check against `/health` |
| MySQL container | Official `mysql:8.0` image | EC2, inside Docker | Port 3306 reachable only inside the Docker network, **not** published on the host; health check via `mysqladmin ping` |
| User-defined bridge network | Docker network `app-network` (Compose) or `flask-net` (manual scripts) | Docker host | Gives containers an embedded DNS server so `mysql` / `mysql-db` resolve to the MySQL container |
| Named volume | `flask-mysql-app_mysql_data` (Compose) or `flask-mysql-data` (manual) | `/var/lib/docker/volumes/...` on the EC2 host | Mounted at `/var/lib/mysql`; keeps the database alive when containers are removed |
| `.env` file | Local configuration and secrets | Project directory on the host | Read by Compose automatically and by `scripts/run-container.sh`; excluded from Git |

---

## 2. Architecture diagram

```mermaid
flowchart LR
    user["Browser<br/>laptop or phone"]

    subgraph aws["AWS EC2 instance - Ubuntu"]
        sg["Security group<br/>inbound TCP 5000, TCP 22<br/>NO inbound 3306"]
        subgraph dockerhost["Docker Engine on the host"]
            subgraph net["User-defined bridge network<br/>app-network (Compose) / flask-net (manual)"]
                flask["Flask container<br/>Gunicorn :5000<br/>user appuser<br/>publishes host :5000 to 5000"]
                mysql["MySQL container<br/>mysql:8.0 :3306<br/>not published"]
            end
            vol[("Named volume<br/>mysql_data -> /var/lib/mysql")]
        end
    end

    user -->|"HTTP :5000"| sg
    sg -->|"host port 5000"| flask
    flask -->|"MySQL protocol :3306<br/>DNS name mysql (Compose) or mysql-db (manual)"| mysql
    mysql --- vol
```

The same picture, simplified for the Compose workflow:

```mermaid
flowchart TB
    internet((Internet)) -->|":5000"| hostport["EC2 host port 5000"]
    hostport --> flaskc
    subgraph compose["Docker Compose project flask-mysql-app"]
        subgraph network["app-network (bridge)"]
            flaskc["service flask<br/>image flask-mysql-app:1.0.0<br/>Gunicorn :5000"]
            mysqlc["service mysql<br/>image mysql:8.0<br/>:3306 internal only"]
        end
        vol2[("volume mysql_data")]
        flaskc -->|"mysql:3306"| mysqlc
        mysqlc --> vol2
    end
    env[".env"] -.->|"interpolation"| compose
```

---

## 3. The application (`app.py`)

`app.py` is the existing Flask application, unchanged. Structure:

| Lines | What it does | Why it matters in Docker |
|---|---|---|
| 1-5 | Imports `os`, `socket`, `pymysql`, and Flask helpers | `os.environ` is the only configuration source; `socket.gethostname()` is displayed in the page footer so you can see which container served the request |
| 7 | `app = Flask(__name__)` | The FLASK app object. Gunicorn's target is `app:app` = "module `app.py`, variable `app`" |
| 9-16 | `DB_CONFIG = {...}` read from `MYSQL_HOST`, `MYSQL_PORT`, `MYSQL_USER`, `MYSQL_PASSWORD`, `MYSQL_DB` | Values are read **once at import time**. Changing container environment variables later requires recreating the container; after editing `.env`, `docker compose up -d` recreates it with the new values (a plain `restart` keeps the old environment) |
| 19-20 | `get_conn()` returns a new PyMySQL connection | Every request opens and closes its own short-lived connection; no pooling or long-lived connection that could go stale when MySQL restarts |
| 23-48 | `init_db()` and `ensure_db()` | `CREATE TABLE IF NOT EXISTS messages (id INT AUTO_INCREMENT PRIMARY KEY, message TEXT)`, run lazily the first time a worker handles `/` or `/submit`. `_db_ready` is a per-process flag |
| 51-55 | `GET /health` | Returns `{"status": "ok"}`. Deliberately does not touch the database |
| 58-68 | `GET /` | Calls `ensure_db()`, selects all messages, renders `index.html` with them |
| 71-82 | `POST /submit` | Reads the form field `new_message`, inserts a row, returns `{"message": ...}` as JSON |
| 85-87 | `if __name__ == '__main__': app.run(...)` | Flask's development server. **Not used inside the container** — the image runs Gunicorn. Kept so the app can still be run directly for local debugging |

### What Gunicorn changes compared to `python app.py`

- Gunicorn starts **2 worker processes** (`--workers 2`) from the same image. Each worker imports
  `app.py` and reads the environment independently, so `DB_CONFIG` and `_db_ready` exist once
  per worker.
- The first request on a fresh database can be handled by either worker. Both run
  `CREATE TABLE IF NOT EXISTS`, which is idempotent, so the table is created once and the
  operation is harmless if the second worker repeats it.
- Logs go to stdout/stderr (`--access-logfile -`, `--error-logfile -`), which is what
  `docker logs` and `docker compose logs` read.
- Debug mode is never enabled in the image. `app.run(debug=...)` only runs when you execute
  `python app.py` by hand.

---

## 4. Request flows

### 4.1 `GET /health`

```mermaid
sequenceDiagram
    autonumber
    participant D as Docker health check
    participant G as Gunicorn on port 5000
    participant A as app.py
    D->>G: HTTP GET 127.0.0.1:5000/health
    G->>A: health()
    A-->>G: 200 {"status": "ok"}
    G-->>D: 200 OK
    Note over D: marked healthy after first success
```

The Dockerfile `HEALTHCHECK` runs this every 30 seconds. Compose's health check for the `flask`
service runs the same URL every 15 seconds. Because `/health` does not query MySQL, a database
outage alone does not make the web container "unhealthy". That is intentional (the code comment
in `app.py` explains the reasoning: a DB blip should not cause a load balancer to pull every web
instance out of rotation). It also means `healthy` on the Flask container only proves the web
process is up; to prove the database path works, request `/` (see section 11).

### 4.2 `GET /`

```mermaid
sequenceDiagram
    autonumber
    participant B as Browser
    participant G as Gunicorn worker
    participant A as app.py
    participant M as MySQL container
    B->>G: GET /
    G->>A: hello()
    A->>A: ensure_db() -> init_db() on first use
    A->>M: CONNECT as MYSQL_USER to MYSQL_DB
    A->>M: CREATE TABLE IF NOT EXISTS messages (first use per worker)
    A->>M: SELECT message FROM messages
    M-->>A: rows
    A-->>B: 200 HTML (index.html rendered with messages + hostname)
```

### 4.3 `POST /submit`

```mermaid
sequenceDiagram
    autonumber
    participant B as Browser JS
    participant G as Gunicorn worker
    participant A as app.py
    participant M as MySQL container
    participant V as mysql_data volume
    B->>G: POST /submit (form field new_message)
    G->>A: submit()
    A->>M: CONNECT (env values from DB_CONFIG)
    A->>M: INSERT INTO messages (message) VALUES (%s)
    M->>V: write to InnoDB files under /var/lib/mysql
    M-->>A: OK
    A-->>B: 200 {"message": "..."}
    Note over B: page JavaScript appends the returned message, and a reload shows it again from MySQL
```

### 4.4 Full path from the browser on EC2

```text
Browser
  -> http://<EC2_PUBLIC_IP>:5000/            (TCP port 5000 on the instance's public IP)
  -> EC2 security group                      (must allow inbound TCP 5000 from your IP)
  -> Docker's port publishing on the host    (host 0.0.0.0:5000 -> container :5000, set by "ports:" or -p)
  -> Flask container's network namespace     (Gunicorn listening on 0.0.0.0:5000)
  -> Gunicorn worker -> Flask route
  -> PyMySQL connection to "mysql":3306      (resolved by Docker's embedded DNS to the MySQL container IP)
  -> MySQL container -> mysql_data volume at /var/lib/mysql
```

Two separate hops matter:

1. **Internet to Flask** is published through the host port. Only this port is exposed.
2. **Flask to MySQL** never leaves the Docker network. MySQL has no `ports:` entry, so there is
   no host port 3306 and no way to reach it from outside the EC2 instance.

---

## 5. Why `localhost` does not work between containers

Every container has its own network namespace and its own loopback interface. `localhost` inside
the Flask container means "the Flask container", and `127.0.0.1:3306` there points at nothing
(unless Flask and MySQL were in the same container, which is an anti-pattern).

On a **user-defined bridge network**, Docker runs an embedded DNS server at `127.0.0.11`. Any
container attached to that network can resolve:

- the **container name** of other containers on the same network, and
- in Compose, the **service name** (`mysql`).

```text
Flask container:  MYSQL_HOST=mysql    -> resolved by 127.0.0.11 -> e.g. 172.18.0.2
Manual workflow:  MYSQL_HOST=mysql-db -> resolved by 127.0.0.11 -> e.g. 172.18.0.2
```

On Docker's **default** `bridge` network this name resolution does **not** exist (only
`--link` could emulate it, and that is deprecated). This is why `scripts/run-container.sh`
creates `flask-net` explicitly and attaches both containers to it, instead of using `docker run`
without `--network`.

If the MySQL container is recreated it may get a new IP, but that is fine: Flask keeps asking
for the name `mysql` / `mysql-db` and DNS returns the current IP. Hard-coding IPs would break on
every recreate.

---

## 6. Networks

| Property | Compose | Manual script |
|---|---|---|
| Network name | `flask-mysql-app_app-network` (Compose prefixes the project name) | `flask-net` |
| Driver | bridge | bridge |
| Created by | `docker compose up` | `run-container.sh` (`docker network create --driver bridge`) |
| Service-to-service DNS | service name `mysql` | container name `mysql-db` |
| Published ports | host `${APP_PORT:-5000}` -> Flask 5000 only | host `${APP_PORT}` -> Flask 5000 only |

Things that are **not** on the network: your browser, the EC2 host itself (outside the published
port), and any container started without `--network`.

Useful checks:

```bash
docker network ls
docker network inspect flask-mysql-app_app-network
docker network inspect flask-net
docker exec flask-app getent hosts mysql-db          # or python socket.gethostbyname
docker compose exec flask python -c "import socket; print(socket.gethostbyname('mysql'))"
```

---

## 7. Volumes and data lifecycle

MySQL stores its data directory at `/var/lib/mysql`. Without a volume, that directory lives in
the container's writable layer and is deleted together with the container. Both workflows mount
a named volume there:

| Workflow | Volume name | Mount |
|---|---|---|
| Compose | `flask-mysql-app_mysql_data` | `mysql_data:/var/lib/mysql` |
| Manual | `flask-mysql-data` | `flask-mysql-data:/var/lib/mysql` |

A **named volume** is a directory Docker manages under `/var/lib/docker/volumes/<name>/_data`.
It is independent of any container's lifecycle. The Compose project name is pinned with the
top-level `name: flask-mysql-app`, so the volume name is stable no matter which directory you run
Compose from.

### What survives what

| Action | Flask container | MySQL container | MySQL data (volume) | Built image |
|---|---|---|---|---|
| `docker compose restart` | restarted | restarted | kept | kept |
| `docker compose down` | removed | removed | **kept** | kept |
| `docker compose down -v` | removed | removed | **DELETED** | kept |
| `docker rm -f mysql-db` (manual) | — | removed | **kept** | kept |
| `docker volume rm ...` | — | — | **DELETED** | kept |
| EC2 instance termination (EBS root deleted) | gone | gone | **gone** | gone |

The last row is the cloud reality: a Docker volume lives on the instance's root EBS volume. If
the instance is terminated and its storage is deleted, the volume goes with it. Persistent in
Docker does not mean backed up. For real data you would add a backup routine (for example the
`mysqldump` command shown in `TROUBLESHOOTING.md`) or use a managed database.

### First-start initialisation

The official MySQL entrypoint runs its initialisation only when `/var/lib/mysql` is empty. It
creates:

- the `root` account with `MYSQL_ROOT_PASSWORD` (usable from inside the container),
- the database `MYSQL_DATABASE`,
- the user `MYSQL_USER` with password `MYSQL_PASSWORD`, granted privileges on that database.

After that moment, those environment variables are ignored. Changing them in `.env` later does
not change the database — see `TROUBLESHOOTING.md`, issues 7 and 8. The `messages` table is
created by the application on first use, not by the entrypoint.

---

## 8. Environment variable flow

```mermaid
flowchart LR
    envfile[".env<br/>(not in Git)"] -->|"Compose interpolation ${VAR}"| compose["docker-compose.yml"]
    envfile -->|"load_env in run-container.sh"| script["docker run -e ..."]
    compose -->|"container env"| flask["flask container"]
    compose -->|"container env"| mysql["mysql container"]
    script -->|"container env"| flask2["flask-app"]
    script -->|"container env"| mysql2["mysql-db"]
```

| Variable (`.env`) | Compose usage | Manual script usage | Consumed by | Purpose |
|---|---|---|---|---|
| `MYSQL_ROOT_PASSWORD` | `mysql.environment.MYSQL_ROOT_PASSWORD` | `-e MYSQL_ROOT_PASSWORD` on MySQL | MySQL image | Sets the root password on first init; used by the health check; never given to Flask |
| `MYSQL_DB` | `mysql.environment.MYSQL_DATABASE` and `flask.environment.MYSQL_DB` | same names via `-e` | MySQL (create DB) and Flask (`DB_CONFIG['database']`) | Database name |
| `MYSQL_USER` | `mysql.environment.MYSQL_USER` and `flask.environment.MYSQL_USER` | same | MySQL (create user) and Flask | Least-privilege application user |
| `MYSQL_PASSWORD` | `mysql.environment.MYSQL_PASSWORD` and `flask.environment.MYSQL_PASSWORD` | same | MySQL (set password) and Flask | Password for `MYSQL_USER` |
| `APP_PORT` | `flask.ports: "${APP_PORT:-5000}:5000"` | `-p "${APP_PORT}:5000"` | Docker port publishing | Host port for the web UI |
| `IMAGE_NAME` | `flask.image: "${IMAGE_NAME:-flask-mysql-app}:${IMAGE_TAG:-1.0.0}"` | image to run | `build-image.sh`, `run-container.sh`, `cleanup.sh` | Image repository/name |
| `IMAGE_TAG` | same | same | same scripts | Image tag (version) |

Notes:

- `MYSQL_HOST` and `MYSQL_PORT` are **not** in `.env`. Compose hard-codes `MYSQL_HOST: mysql` and
  `MYSQL_PORT: "3306"` for the Flask service, and `run-container.sh` sets
  `MYSQL_HOST=${MYSQL_CONTAINER}` (default `mysql-db`). These are topology facts about the
  workflow, not secrets.
- The variable names inside the containers match `app.py` exactly: `MYSQL_HOST`, `MYSQL_PORT`,
  `MYSQL_USER`, `MYSQL_PASSWORD`, `MYSQL_DB`.
- `.env` is read automatically by Compose from the project directory. The two shell scripts that
  need it (`run-container.sh`, `cleanup.sh`) parse it with a small `load_env` function that does
  not execute the file (no `source .env`), so a stray line in `.env` cannot run commands.
- Compose guards the four MySQL variables with `${VAR:?...}`, so a missing `.env` fails with a
  readable error instead of starting MySQL with an empty password. `run-container.sh` refuses to
  run while placeholder values from `.env.example` are still present.

---

## 9. Health checks and startup order

| Container | Check | Interval / timeout / retries / start period | What it proves |
|---|---|---|---|
| MySQL (Compose) | `mysqladmin ping -h 127.0.0.1 -u root -p"$MYSQL_ROOT_PASSWORD" --silent` | 10s / 5s / 10 / 30s | The server is accepting connections; the password inside the container is the one it was initialised with |
| MySQL (manual script) | same `--health-cmd` passed to `docker run` | 10s / 5s / 10 / 30s | same |
| Flask (Dockerfile) | `python -c "urllib.request.urlopen('http://127.0.0.1:5000/health')"` | 30s / 5s / 3 / 10s | Gunicorn is serving HTTP and `/health` answers |
| Flask (Compose) | same via `python -c` | 15s / 5s / 5 / 15s | same (Compose-level health for `docker compose ps`) |

Gunicorn only binds the port after importing `app.py`, so a successful `/health` also proves the
app imported cleanly. Startup order in Compose is controlled by:

```yaml
depends_on:
  mysql:
    condition: service_healthy
```

Flask is not started until the MySQL health check has passed. `restart: unless-stopped` then
keeps both services running across crashes and host reboots, except when you deliberately stop
them.

### Startup sequence for `docker compose up -d --build`

1. Compose interpolates `docker-compose.yml` with `.env` (fails fast if a required variable is
   missing).
2. It builds `flask-mysql-app:1.0.0` from `./Dockerfile` (layer cache makes this fast when only
   `app.py`/`templates` changed: the dependency layer is cached).
3. It creates the `app-network` bridge network and the `mysql_data` volume if missing.
4. It starts the `mysql` container and waits: on first start MySQL initialises the data
   directory (creates root, `appdb`, `appuser`), which takes tens of seconds.
5. Once `mysqladmin ping` succeeds and the container is `healthy`, Compose starts `flask`.
6. Gunicorn boots two workers; the container health check calls `/health`; the stack is ready
   when `docker compose ps` shows both services `running` (with `healthy` status).
7. Your first visit to `/` makes a worker run `ensure_db()` and create `messages` if needed.

---

## 10. Manual workflow vs Compose

Both workflows run the same two containers from the same images. They differ in who wires them
together.

| Aspect | Compose (`docker-compose.yml`) | Manual (`scripts/run-container.sh`) |
|---|---|---|
| One command? | `docker compose up -d --build` | build, then run the script |
| Name of DB host | service name `mysql` | container name `mysql-db` |
| Network | `flask-mysql-app_app-network` (auto-created) | `flask-net` (script creates it) |
| Volume | `flask-mysql-app_mysql_data` (auto-created) | `flask-mysql-data` (script creates it) |
| MySQL waits | `depends_on: service_healthy` | script loops on `docker inspect` health status |
| Flask container name | `flask-mysql-app-flask-1` | `flask-app` |
| Re-running after editing code | `docker compose up -d --build` | rebuild image, rerun script (recreates `flask-app`) |
| Best for | daily use, deployment | seeing the primitives Compose hides |

Do not run both at the same time: they would compete for host port 5000, and the database data
would be split across two different volumes.

---

## 11. Verifying the design end to end

```bash
docker compose ps                                   # both services running, mysql healthy
curl -s http://localhost:5000/health                # {"status":"ok"} - web tier only
curl -s -o /dev/null -w '%{http_code}\n' http://localhost:5000/    # 200 - includes a MySQL query
curl -s -X POST -d 'new_message=architecture check' http://localhost:5000/submit
curl -s http://localhost:5000/ | grep -c 'architecture check'      # 1 (message was stored and is rendered)
docker compose exec mysql sh -c 'mysql -u "$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE" -e "SELECT * FROM messages;"'
sudo ss -lntp | grep 3306 || echo "3306 is not published on the host (expected)"
docker compose down && docker compose up -d         # data kept
curl -s http://localhost:5000/ | grep -c 'architecture check'      # still 1
```

---

## 12. Security decisions

| Decision | Reason |
|---|---|
| Run the app as `appuser`, not root | Limits the damage if Gunicorn or the app is compromised |
| No Flask debug mode in the image, Gunicorn instead of the dev server | The Flask debugger allows code execution in the browser and is not a production server |
| MySQL 8.0 with no published port | The database is reachable only from containers on the project network |
| Application connects as a non-root user scoped to one database | The app never needs root privileges inside MySQL |
| `.env` in `.gitignore`, placeholders in `.env.example` | Credentials never enter Git history |
| `.dockerignore` excludes `.env`, `.git`, docs | Secrets and unrelated files are not sent to the build daemon or baked into layers |
| Dependencies pinned in `requirements.txt` | Reproducible builds |
| `/health` does not touch MySQL | A brief database hiccup should not make the web tier look dead |
| Docker group is optional in `install-docker.sh` and documented as root-equivalent | Group membership is a real privilege, not a convenience |

---

## 13. Designed for the next portfolio stages

The image and app are intentionally usable unchanged in later projects (Kubernetes with
kubeadm, EKS, Helm, CI/CD):

- **No Docker Compose dependency in the application.** `app.py` only knows environment variables;
  it never reads Compose files, container names or Docker sockets.
- **One image, one process.** The Flask image runs Gunicorn on port 5000; it can be scheduled by
  anything that runs OCI images.
- **Configuration by environment.** In Kubernetes the same variables become a `Deployment` env
  block fed by a `Secret` (for credentials) and a `Service` named `mysql` supplies the DNS name
  `MYSQL_HOST=mysql`, mirroring what Compose does here.
- **Explicit health endpoint.** `/health` maps to HTTP readiness/liveness probes.
- **Explicit image versioning.** `IMAGE_NAME` / `IMAGE_TAG` and `scripts/build-image.sh` are the
  same tagging convention an image needs before it is pushed to Docker Hub or a container
  registry for a cluster to pull.
- **Stateless web tier.** The Flask container holds no session or upload state; all state lives
  in MySQL, so multiple replicas work without sticky sessions. In Kubernetes the database
  becomes a `StatefulSet` or managed RDS with a `PersistentVolumeClaim` instead of a named Docker
  volume.

Nothing about Kubernetes is implemented in this project; this section only records which
choices keep the door open.
