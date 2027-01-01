# Project 01: Flask Application Deployment Using Docker and Docker Compose

**DevOps portfolio — Stage 1 of 5.** One Flask + MySQL two-tier application, deployed first by
hand with Docker primitives and then with Docker Compose. Project 02
([`02-k8s-2node-ec2-lab/`](../02-k8s-2node-ec2-lab/README.md)) builds a two-node Kubernetes
cluster from scratch with kubeadm and Flannel; later stages cover Amazon EKS, Helm and a CI/CD
pipeline.

> **Project status — honest note.** I wrote and reviewed every file in this directory and ran
> the local checks that do not need Docker: Bash syntax checks, ShellCheck and hadolint on all
> four scripts and the Dockerfile, a test of the `.env` loader, dependency installation in a clean
> virtual environment, a Flask test-client run with a fake database, Compose YAML validation
> against the official Compose Specification schema, and a static consistency check across
> `app.py`, the Dockerfile, Compose and `.env.example`
> (results are listed in [section 18](#18-application-testing)). I then **installed Docker on my
> EC2 instance, deployed the stack there with Docker Compose, and confirmed in the MySQL CLI that
> a message submitted through the app was saved in the `messages` table.** I did not capture
> terminal output or screenshots of that run, so the build and deployment sections below explain
> the steps as a runbook rather than quoting a session log. The image has not been pushed to
> Docker Hub yet (section 16).

---

## Table of Contents

- [2. Project Overview](#2-project-overview)
- [3. Project Objectives](#3-project-objectives)
- [4. What is Docker?](#4-what-is-docker)
- [5. Technology Stack](#5-technology-stack)
- [6. Application Architecture](#6-application-architecture)
- [7. Project Directory Structure](#7-project-directory-structure)
- [8. Prerequisites](#8-prerequisites)
- [9. AWS EC2 Preparation](#9-aws-ec2-preparation)
- [10. Docker Installation](#10-docker-installation)
- [11. Dockerfile Explanation](#11-dockerfile-explanation)
- [12. Image Building](#12-image-building)
- [13. Container Creation](#13-container-creation)
- [14. Docker Networking](#14-docker-networking)
- [15. MySQL Setup](#15-mysql-setup)
- [16. DockerHub Integration](#16-dockerhub-integration)
- [17. Docker Compose Deployment](#17-docker-compose-deployment)
- [18. Application Testing](#18-application-testing)
- [19. Troubleshooting](#19-troubleshooting)
- [20. Cleanup](#20-cleanup)
- [21. What I Learned](#21-what-i-learned)
- [22. Future Improvements](#22-future-improvements)

Companion documents:

- [`TROUBLESHOOTING.md`](TROUBLESHOOTING.md) — 14 common failures with diagnosis and fix
- [`docs/architecture.md`](docs/architecture.md) — deeper dive into request flows, DNS, volumes and env flow
- [`docs/docker-commands.md`](docs/docker-commands.md) — command cheat sheet

---

## 2. Project Overview

This project takes a small two-tier web application and packages it with Docker:

- a **Flask** web tier, served by **Gunicorn** in production style and rendered from one HTML
  template;
- a **MySQL 8.0** database tier that stores messages submitted from the page;
- a **user-defined Docker bridge network** so the two containers find each other by name;
- a **named Docker volume** so the database survives container removal;
- **Docker Compose (V2)** to describe and start the whole stack with one command;
- four **Bash scripts** for Ubuntu (install Docker, build the image, run the manual workflow,
  clean up).

The browser sends a message, Flask inserts it into the `messages` table, and the next page load
reads it back from MySQL. That is enough to demonstrate the parts of Docker I need for later
projects: images, layers, containers, networks, DNS, volumes, health checks and Compose.

### Two ways to run the same stack

| | Workflow A: Docker Compose (recommended) | Workflow B: Manual containers (learning) |
|---|---|---|
| Entry point | `docker compose up -d --build` | `bash scripts/run-container.sh` |
| Container names | `flask-mysql-app-flask-1`, `flask-mysql-app-mysql-1` | `flask-app`, `mysql-db` |
| DB hostname used by Flask | `mysql` (service name) | `mysql-db` (container name) |
| Network | `flask-mysql-app_app-network` | `flask-net` |
| MySQL volume | `flask-mysql-app_mysql_data` | `flask-mysql-data` |
| Best for | daily use and deployment | seeing what Compose does for me |

**Run only one workflow at a time.** Both publish host port 5000 and keep their data in different
volumes.

### Where this project is going

```text
Project 01  Docker + Docker Compose           <- this folder
Project 02  Kubernetes with kubeadm + Flannel <- ../02-k8s-2node-ec2-lab (nginx test workload)
Project 03  Amazon EKS                        <- later
Project 04  Helm chart                        <- later
Project 05  CI/CD with GitHub Actions         <- later
```

Project 02 is a separate kubeadm cluster lab; it does not use this Flask app yet. Projects 03-05
are not in the portfolio yet. Section 22 lists what I plan to do next for this project.

---

## 3. Project Objectives

What I set out to learn and prove with this project, and where each objective is demonstrated:

| # | Objective | Where it lives |
|---|---|---|
| 1 | Explain containers, images, Engine architecture, Hub, networking, volumes, Compose and VMs | [Section 4](#4-what-is-docker) |
| 2 | Understand the existing Flask app, its endpoints, its database access and its environment variables | [Section 6](#6-application-architecture) |
| 3 | Prepare an Ubuntu EC2 instance (instance type, SSH, security group, updates) | [Section 9](#9-aws-ec2-preparation) |
| 4 | Install Docker Engine, CLI, containerd and the Compose V2 plugin on Ubuntu | [`scripts/install-docker.sh`](scripts/install-docker.sh), [section 10](#10-docker-installation) |
| 5 | Write an optimised, non-root Dockerfile that runs Gunicorn without debug mode | [`Dockerfile`](Dockerfile), [section 11](#11-dockerfile-explanation) |
| 6 | Build, tag, run, inspect and remove containers with a configurable image name and tag | [`scripts/build-image.sh`](scripts/build-image.sh), [`scripts/run-container.sh`](scripts/run-container.sh), sections [12](#12-image-building) and [13](#13-container-creation) |
| 7 | Create a custom bridge network and use container DNS instead of `localhost` | [Section 14](#14-docker-networking) |
| 8 | Run MySQL 8.0 with credentials from the environment, a persistent volume and a health check | [Section 15](#15-mysql-setup) |
| 9 | Explain how to tag, push and pull the image through Docker Hub without storing secrets | [Section 16](#16-dockerhub-integration) |
| 10 | Describe the stack declaratively in Docker Compose V2 with `.env` configuration | [`docker-compose.yml`](docker-compose.yml), [section 17](#17-docker-compose-deployment) |
| 11 | Diagnose typical failures with logs, `inspect`, `exec` and the MySQL CLI | [`TROUBLESHOOTING.md`](TROUBLESHOOTING.md), [section 19](#19-troubleshooting) |
| 12 | Keep the application portable for Kubernetes, EKS, Helm and CI/CD | [Section 6.7](#67-why-localhost-cannot-be-the-mysql-hostname) and [section 22](#22-future-improvements) |

---

## 4. What is Docker?

### 4.1 What Docker is and why containerisation helps

Docker packages an application together with everything it needs to run — code, runtime, system
libraries, configuration — into a single artefact called an **image**. When that image is run, it
becomes one or more **containers**: isolated processes that use the host's Linux kernel but see
their own filesystem, network interface, process tree and environment variables.

Before containers I would write "install Python, create a virtualenv, pip install, install MySQL
8.0, configure a user, start Gunicorn with systemd" on every server and hope the servers matched.
Containers make the environment part of the artefact:

- **The same image runs everywhere** — my laptop (Linux container mode), a teammate's machine, an
  EC2 instance, a CI runner, later a Kubernetes node.
- **Isolation** — the Flask container's filesystem and installed packages do not touch the host or
  the MySQL container.
- **Speed** — a container starts in seconds because there is no operating system to boot.
- **Density** — many containers share one kernel, so a small EC2 instance can host more than
  full virtual machines would allow.
- **Reproducibility** — `python:3.13-slim`, `mysql:8.0` and pinned pip versions mean the same
  base layers every time.

### 4.2 Images vs containers

| | Image | Container |
|---|---|---|
| What it is | A read-only template: layers of filesystem + metadata (command, ports, env, user) | A running instance of an image, plus a thin writable layer and a process |
| Analogy | A class or a recipe | An object or a baked cake |
| Lifecycle | Built, tagged, pulled, pushed, deleted | Created, started, stopped, restarted, removed |
| Stored in | Local image store; registries such as Docker Hub | Local Docker engine (listed by `docker ps -a`) |
| Example here | `flask-mysql-app:1.0.0`, `mysql:8.0` | `flask-app`, `mysql-db` |

Deleting a container does not delete its image; changing a container does not change its image.
The next `docker run` from the same image starts clean again — which is exactly why the MySQL
data needs a **volume** (section 4.6).

### 4.3 Docker Engine architecture

```mermaid
flowchart LR
    cli["docker CLI<br/>docker build / run / ps"] -->|"REST over /var/run/docker.sock"| dockerd["dockerd<br/>Docker daemon"]
    compose["docker compose CLI"] -->|"same Docker API"| dockerd
    dockerd -.->|"pull / push images"| registry["Registry<br/>(Docker Hub)"]
    dockerd --> containerd["containerd<br/>image pull, container lifecycle"]
    containerd --> shim["containerd-shim<br/>keeps container alive"]
    shim --> runc["runc<br/>creates the container from an OCI bundle"]
    runc --> proc["Container process (PID 1)<br/>namespaces + cgroups + writable layer"]
```

- **Client (`docker`)** — the command you type. It translates commands into API calls and talks to
  the daemon over the Unix socket `/var/run/docker.sock`.
- **Daemon (`dockerd`)** — the background service (`docker.service` on Ubuntu) that does the
  work: builds images, manages networks and volumes, pulls from registries.
- **containerd** — the container runtime that pulls images and supervises container lifecycle.
- **runc** — the low-level tool that creates the Linux namespaces (isolation) and cgroups
  (resource limits) for a container and starts its process.
- **Registry** — where images are stored and shared; Docker Hub is the default public one.

Why this matters in practice: `permission denied ... docker.sock` (issue 2) means the client
cannot reach the daemon; "daemon not running" (issue 1) means there is no daemon to talk to; and
running a container with `-v /:/host` from the `docker` group is effectively root on the host
because the daemon does the mounting.

### 4.4 Docker Hub

Docker Hub is the default public registry (`docker.io`). `mysql:8.0` and `python:3.13-slim` in my
Dockerfile and Compose file are pulled from it. I can also push my own image under
`<dockerhub-username>/flask-mysql-app:<tag>` so another machine can pull and run it — covered in
[section 16](#16-dockerhub-integration). Images without a registry prefix come from Docker Hub;
later, EKS will pull from Amazon ECR using the same image/tag concept.

### 4.5 Docker networking

Every container gets its own network namespace and virtual ethernet interface. Docker connects
interfaces to **networks**. The important types for this project:

| Network | Behaviour | Used here? |
|---|---|---|
| `bridge` (the default) | Containers get an IP and can reach the internet via NAT, but **no DNS between containers** | No — not for the app |
| User-defined bridge (`docker network create` / Compose) | Same NAT, **plus an embedded DNS server** so containers resolve each other by name or alias | **Yes** — `app-network` / `flask-net` |
| `host` | Container shares the host's network stack; no port mapping | No — would expose MySQL and hurt portability |
| `none` | No network | No |
| `overlay` | Multi-host networking for Swarm/Kubernetes-like setups | Not in this project |

Port publishing (`-p 5000:5000` or Compose `ports:`) is separate from the network: it tells Docker
to forward a host port to a container port. A container with no published port is still reachable
from other containers on the same network — which is how MySQL is exposed to Flask and nothing
else.

### 4.6 Docker volumes

A container's writable layer disappears with the container. A **volume** is storage managed by
Docker (usually under `/var/lib/docker/volumes/<name>/_data`) that exists independently and is
mounted into a path in the container. Here `mysql_data` / `flask-mysql-data` is mounted at
`/var/lib/mysql`, so messages survive `docker compose down` and `docker rm mysql-db`. Only an
explicit `docker compose down -v`, `docker volume rm` or `cleanup.sh --volumes` deletes it.

Volumes are not backups: on a single EC2 instance the volume lives on the root EBS volume. If the
instance is terminated and the EBS volume is deleted, the data is gone (section 9.6 has the
reminder).

### 4.7 Docker Compose

Compose is a tool for describing several containers, their networks and volumes in one
declarative YAML file and managing them as one project. Instead of remembering three `docker`
commands with a dozen flags each, `docker-compose.yml` records the topology, `.env` holds local
values, and `docker compose up -d --build` creates everything in dependency order. Compose also
gives me `ps`, `logs`, `config`, `down` and health-aware startup (`depends_on:
condition: service_healthy`), which plain `docker run` does not.

### 4.8 Docker vs virtual machines

```mermaid
flowchart TB
    subgraph vm["Virtual machines"]
        direction LR
        app1["App"] --> libs1["Bins / libs"] --> guest1["Guest OS"] --> hyper1["Hypervisor"] --> hw1["Hardware"]
        app2["App"] --> libs2["Bins / libs"] --> guest2["Guest OS"] --> hyper1
    end
    subgraph ct["Containers"]
        direction LR
        c1["App A"] --> l1["Bins / libs"] --> eng["Docker Engine"] --> hostos["Host OS"] --> hw2["Hardware"]
        c2["App B"] --> l2["Bins / libs"] --> eng
    end
```

| | Virtual machine | Container |
|---|---|---|
| Boots | Its own full OS kernel | A process on the host kernel |
| Size on disk | Gigabytes | Megabytes (my image is a few hundred MB) |
| Start time | Tens of seconds to minutes | Under a second to a few seconds |
| Isolation | Strong (hardware virtualisation) | Process-level (namespaces, cgroups); weaker boundary |
| Guest OS | Different OS from the host possible | Must match the host kernel family (Linux containers on a Linux host) |
| Density | A few per server | Many per server |
| Typical use | Full isolation, different OSes, legacy apps | Application packaging and microservices |

One consequence: because containers share the host kernel, on Windows/macOS Docker Desktop
actually runs a small Linux VM behind the scenes, and on EC2 our containers are Linux processes on
the Ubuntu host.

### 4.9 How Docker maps onto this project

| Docker concept | In this project |
|---|---|
| Image | `flask-mysql-app:1.0.0` (built here), `mysql:8.0` (official) |
| Container | `flask-app` (Gunicorn), `mysql-db` (mysqld) |
| Network | user-defined bridge `flask-net` / `app-network` |
| Port publishing | host `5000` -> container `5000` (Flask only) |
| Volume | `flask-mysql-data` / `mysql_data` -> `/var/lib/mysql` |
| Env vars | `MYSQL_*`, passed from `.env` at container creation |
| Health check | MySQL: `mysqladmin ping`; Flask: HTTP `GET /health` |
| Compose | `docker-compose.yml` wires all of the above together |

---

## 5. Technology Stack

| Layer | Technology | Version / image | Why this choice |
|---|---|---|---|
| Language | Python | 3.13 in the image (`python:3.13-slim`) | Current stable Python; slim Debian image is small and ships glibc |
| Web framework | Flask | `3.1.3` (pinned) | Existing application code |
| WSGI server | Gunicorn | `26.2.0` (pinned) | Production-style server; Flask's dev server is not for deployment |
| Database driver | PyMySQL | `1.2.3` (pinned) | Existing application code |
| Crypto helper | cryptography | `50.0.2` (pinned) | Needed by PyMySQL for MySQL 8's `caching_sha2_password` auth |
| Database | MySQL | `8.0` (`mysql:8.0`) | Existing application target; official image with health check support |
| Container runtime | Docker Engine, Docker CLI, containerd | latest stable from Docker's apt repo | Installed by `scripts/install-docker.sh` |
| Compose | Docker Compose V2 plugin | `docker-compose-plugin` | `docker compose` (with a space), the current CLI |
| Image builder | BuildKit via `docker-buildx-plugin` | installed with Engine | Faster, better-cached builds |
| Host OS | Ubuntu Server | 22.04 LTS or 24.04 LTS on EC2 | Simple, well documented, Docker's official Ubuntu repo |
| Front end | HTML + CSS + vanilla JavaScript | `templates/index.html` | Existing template, rebranded text only |
| Config | `.env` + `docker-compose.yml` | Compose Specification (no `version:` key) | Keeps secrets out of Git |

---

## 6. Application Architecture

### 6.1 What the application does

The app is a two-tier web application:

1. A browser opens `/` and gets an HTML page listing messages from MySQL.
2. Typing a message and submitting it makes the page's JavaScript send `POST /submit` with the
   form field `new_message`; the app stores it in the `messages` table and returns JSON; the
   JavaScript appends the message to the list without reloading.
3. A reload (or another visitor) reads the stored rows from MySQL again.
4. `/health` returns a small JSON document without touching the database.

```mermaid
flowchart LR
    browser["Browser<br/>templates/index.html + JS"]

    subgraph ec2["AWS EC2 instance - Ubuntu"]
        sg["Security group<br/>inbound TCP 5000 from my IP<br/>NO inbound 3306"]
        subgraph host["Docker Engine"]
            subgraph net["User-defined bridge network<br/>app-network (Compose) / flask-net (manual)"]
                flask["Flask container<br/>Gunicorn, 2 workers, :5000<br/>user appuser<br/>publishes host :5000 -> 5000"]
                mysql["MySQL container<br/>mysql:8.0, :3306<br/>not published on the host"]
            end
            vol[("Named volume<br/>mysql_data -> /var/lib/mysql")]
        end
    end

    browser -->|"HTTP :5000"| sg
    sg -->|"host port 5000"| flask
    flask -->|"MySQL protocol :3306<br/>DNS name mysql (Compose) or mysql-db (manual)"| mysql
    mysql --- vol
```

### 6.2 Code structure

| File | Role |
|---|---|
| `app.py` | The whole Flask application: config, database helpers and three routes |
| `templates/index.html` | Single page template: form, message list, dark theme, JavaScript for `POST /submit` |
| `requirements.txt` | Pinned Python dependencies installed into the image |
| `Dockerfile` | Builds the application image |
| `docker-compose.yml` | Declares the MySQL and Flask services, network and volume |
| `.env.example` | Template for local configuration (placeholders only) |
| `scripts/*.sh` | Ubuntu helper scripts (install, build, manual run, cleanup) |
| `docs/*`, `TROUBLESHOOTING.md` | Explanations, cheat sheet and failure guide |

`app.py` in detail (it is the existing application, unmodified):

| Part | Lines | What it does |
|---|---|---|
| Configuration | 9-16 | Builds `DB_CONFIG` from `MYSQL_HOST`, `MYSQL_PORT`, `MYSQL_USER`, `MYSQL_PASSWORD`, `MYSQL_DB` once at import time |
| Connection helper | 19-20 | `get_conn()` returns a new `pymysql.connect(**DB_CONFIG)` |
| Table bootstrap | 23-48 | `init_db()` runs `CREATE TABLE IF NOT EXISTS messages (id INT AUTO_INCREMENT PRIMARY KEY, message TEXT)` and sets a per-process `_db_ready` flag; `ensure_db()` calls it when the flag is false |
| `/health` | 51-55 | Returns `{"status": "ok"}`; does not touch MySQL |
| `/` | 58-68 | `ensure_db()`, `SELECT message FROM messages`, renders `index.html` with `messages` and `socket.gethostname()` |
| `/submit` | 71-82 | Reads `request.form.get('new_message')`, `ensure_db()`, parameterised `INSERT`, returns `{"message": ...}` |
| Direct run | 85-87 | `app.run(host='0.0.0.0', port=5000, debug=...)` only when executed with `python app.py`; **not used in the container** |

Two details worth knowing before debugging:

- `DB_CONFIG` is read at **import time**. A running container does not notice changes to `.env`;
  recreate it with `docker compose up -d` so the new values are passed in at container creation.
  A plain `docker compose restart flask` keeps the existing container environment, so it does not
  apply new `.env` values.
- `_db_ready` is a Python module variable, so under Gunicorn's 2 workers it exists **per worker**.
  The first request handled by each worker calls `init_db()` once. `CREATE TABLE IF NOT EXISTS` is
  idempotent, so both workers racing on a fresh database is harmless.

### 6.3 API endpoints

| Method | Path | Purpose | Touches MySQL? | Success response |
|---|---|---|---|---|
| `GET` | `/health` | Liveness check used by the Docker health check | No | `200` `{"status": "ok"}` |
| `GET` | `/` | Render the page with all saved messages; creates the table on first use | Yes: optional `CREATE TABLE`, then `SELECT` | `200` HTML |
| `POST` | `/submit` | Insert a message; form field `new_message` | Yes: `INSERT` | `200` JSON `{"message": "<text>"}` |

If MySQL is unreachable, `/health` still answers 200 while `/` and `/submit` return HTTP 500 and
the traceback appears in `docker compose logs flask`. That difference is useful when diagnosing:
"container healthy but page 500" points at the database path, not at Gunicorn.

### 6.4 How Flask talks to MySQL

```mermaid
sequenceDiagram
    autonumber
    participant B as Browser
    participant F as Gunicorn worker - app.py
    participant M as MySQL container
    participant V as mysql_data volume
    B->>F: POST /submit (new_message = "hello")
    F->>M: PyMySQL connect (MYSQL_HOST=mysql, 3306, MYSQL_USER, MYSQL_PASSWORD, MYSQL_DB)
    F->>M: CREATE TABLE IF NOT EXISTS messages (first use per worker only)
    F->>M: INSERT INTO messages (message) VALUES (%s)
    M->>V: write InnoDB pages under /var/lib/mysql
    M-->>F: OK
    F-->>B: 200 {"message": "hello"}
    Note over B: JavaScript appends the message, and a reload reads it back with GET /
```

- **Driver:** PyMySQL speaks the MySQL client protocol over TCP to port 3306 on the host named by
  `MYSQL_HOST`.
- **Connection per request:** every route opens a connection with `get_conn()` and closes it in a
  `finally` block. Simple and robust for a lab application; MySQL handles the connection churn and
  restarts do not leave stale pooled connections.
- **Parameterised queries:** user input is passed as a parameter (`%s`), never formatted into the
  SQL string, which prevents SQL injection.
- **Table creation belongs to the app:** MySQL's official image creates the database and user on
  first start, but the `messages` table is created lazily by `init_db()`. That is why a brand-new
  database shows no tables until the app has served `/` or `/submit`, and why the app keeps
  working if the database starts after the app (relevant later on RDS).
- **Authentication:** MySQL 8's default `caching_sha2_password` plugin needs the `cryptography`
  package on the client side over a non-TLS connection, which is why it is pinned in
  `requirements.txt`.
- **Connection reuse is deliberately absent:** no pooling, no ORM, nothing that assumes a long-lived
  MySQL process. That keeps the app portable to a managed database later.

### 6.5 Environment variables

Read by `app.py`:

| Variable | Fallback in `app.py` if unset | Set by Compose | Set by `run-container.sh` | Meaning |
|---|---|---|---|---|
| `MYSQL_HOST` | `localhost` | `mysql` | `${MYSQL_CONTAINER}` (`mysql-db`) | Hostname of the MySQL server |
| `MYSQL_PORT` | `3306` | `3306` | `3306` | MySQL port |
| `MYSQL_USER` | `default_user` | `${MYSQL_USER}` | `${MYSQL_USER}` | Application database user |
| `MYSQL_PASSWORD` | `default_password` | `${MYSQL_PASSWORD}` | `${MYSQL_PASSWORD}` | Application user's password |
| `MYSQL_DB` | `default_db` | `${MYSQL_DB}` | `${MYSQL_DB}` | Database name |
| `FLASK_DEBUG` | only read by `python app.py` | not set | not set | Must stay off in containers |

The fallbacks (`default_user`, `default_password`, `localhost`) are not real credentials; they
just let the file run outside Docker. Containers always receive explicit values, so the
fallbacks are never used there.

Values in `.env` (not read by the app directly, only used to configure Compose and the scripts):

| Variable | Consumed by | Example value in `.env.example` |
|---|---|---|
| `MYSQL_ROOT_PASSWORD` | MySQL image (first start + health check) | `replace_with_a_strong_root_password` |
| `MYSQL_DB` | MySQL as `MYSQL_DATABASE`, Flask as `MYSQL_DB` | `appdb` |
| `MYSQL_USER` | MySQL as `MYSQL_USER`, Flask as `MYSQL_USER` | `appuser` |
| `MYSQL_PASSWORD` | MySQL as `MYSQL_PASSWORD`, Flask as `MYSQL_PASSWORD` | `replace_with_a_strong_app_password` |
| `APP_PORT` | host side of the Flask port mapping | `5000` |
| `IMAGE_NAME` | build/run/cleanup scripts and Compose `image:` | `flask-mysql-app` |
| `IMAGE_TAG` | same | `1.0.0` |

### 6.6 Why the database credentials are not in the code

`app.py` has no password or host name written into it. The Dockerfile does not copy `.env`
(`.dockerignore` keeps it out of the build context entirely). `docker-compose.yml` only contains
variable references such as `${MYSQL_PASSWORD:?...}`, and `.env.example` contains placeholders.
The real `.env` is listed in `.gitignore`. This is the twelve-factor "config in the environment"
idea and the same pattern Kubernetes `Secret` objects will use later.

### 6.7 Why `localhost` cannot be the MySQL hostname

When two processes run on one machine, `localhost`/`127.0.0.1` points at that machine. With
Docker, each container has its **own** network namespace, so `localhost` inside the Flask
container is the Flask container itself. `127.0.0.1:3306` there is "MySQL inside the web
container", which does not exist, and the connection is refused.

On a user-defined bridge network, Docker runs an embedded DNS server (`127.0.0.11`). Containers
attached to it resolve other containers by **name**:

- Compose workflow: `MYSQL_HOST=mysql` (the service name).
- Manual workflow: `MYSQL_HOST=mysql-db` (the container `--name`).

Docker's default `bridge` network has no such name resolution, which is why both workflows create
their own network. `docs/architecture.md#5-why-localhost-does-not-work-between-containers` has the
full explanation and the test commands.

**Portability note.** Because `MYSQL_HOST` is just an environment variable, the same image works
in Compose (`mysql`), in the manual setup (`mysql-db`), against RDS (the RDS endpoint), and later
in Kubernetes (a `Service` named `mysql`). Nothing in the application depends on Compose or on
Docker.

---

## 7. Project Directory Structure

```text
devops-portfolio/
└── 01-docker/
    ├── README.md                 # this document: concepts, runbook, lessons
    ├── TROUBLESHOOTING.md        # 14 failure scenarios + debugging toolkit
    ├── app.py                    # existing Flask app (unmodified)
    ├── requirements.txt          # pinned Python dependencies
    ├── Dockerfile                # image: python:3.13-slim, non-root, Gunicorn, health check
    ├── .dockerignore             # keeps .env, .git, docs out of the build context
    ├── docker-compose.yml        # Compose V2: mysql + flask services, network, volume
    ├── .env.example              # placeholder configuration, committed to Git
    ├── .gitignore                # excludes .env and Python artefacts
    ├── templates/
    │   └── index.html            # existing page template (header/footer text rebranded)
    ├── scripts/
    │   ├── install-docker.sh     # installs Docker Engine + Compose V2 on Ubuntu (sudo)
    │   ├── build-image.sh        # docker build with configurable IMAGE_NAME / IMAGE_TAG
    │   ├── run-container.sh      # manual workflow: network, MySQL, Flask, health waits
    │   └── cleanup.sh            # safe cleanup; --volumes / --images are destructive
    └── docs/
        ├── architecture.md       # request flows, DNS, volumes, env flow, portability
        └── docker-commands.md    # Docker / Compose / MySQL command cheat sheet
```

The parent folder `devops-portfolio/` is the umbrella repository for all five projects, with each
project in its own numbered folder. This folder is published as `01-docker/` at
<https://github.com/NekoChongus/devops-portfolio>, next to Project 02 in
[`02-k8s-2node-ec2-lab/`](../02-k8s-2node-ec2-lab/README.md) (section 20.5 shows the commands used
for this folder).

---

## 8. Prerequisites

### Accounts and tools

| Item | Needed for | Notes |
|---|---|---|
| AWS account | Running EC2 | Free-tier eligible if available; otherwise a `t3.small` costs a few cents per hour |
| EC2 key pair (`.pem`) | SSH | Created in the EC2 console; keep it out of the repository |
| Terminal with OpenSSH (`ssh`, `scp`) | Connecting to EC2 | Built into Windows 10/11 PowerShell, macOS and Linux |
| Web browser | Testing the UI | Any browser |
| `curl` | Testing the endpoints from the shell | Preinstalled on Ubuntu; `curl.exe` ships with modern Windows |
| Git (optional) | Cloning / publishing the project | Not needed if copying with `scp` |
| Docker Desktop (optional) | Running locally on Windows/macOS | Not required; everything can run on EC2 |

### Knowledge assumed

Basic Linux commands (`cd`, `ls`, `cat`, `nano`), basic Git, what an IP address and TCP port are.
No previous Docker experience is assumed — section 4 is the introduction I used.

### What is deliberately **not** needed

Node, nginx, a domain name, an AWS load balancer or RDS. They are not part of this stage.

---

## 9. AWS EC2 Preparation

> I did not create, modify or delete any AWS resource while writing this project. This section is
> the plan I follow in the AWS console (or with my own Terraform from another project). All IP
> addresses, key paths and names are placeholders.

### 9.1 Launching an Ubuntu EC2 instance

In the EC2 console: **Launch instance** and use these values.

| Setting | Value to choose | Why |
|---|---|---|
| Name | `devops-01-docker` | Easy to find later |
| AMI | **Ubuntu Server 24.04 LTS (HVM), SSD Volume Type** (22.04 LTS also works) | `install-docker.sh` supports both |
| Architecture | `x86_64` (amd64) for `t3.*`, or `arm64` for `t4g.*` | Docker publishes packages for both; the script checks the architecture |
| Instance type | `t3.small` (2 vCPU, 2 GB) recommended; `t3.micro`/`t2.micro` (1 GB) only with swap | MySQL 8.0 and Docker together are tight in 1 GB (see below) |
| Key pair | Create a new RSA/ED25519 key pair named `<key-pair-name>`, download `<key-pair-name>.pem` | SSH access |
| Storage | 16 GB gp3 (8 GB default is the minimum; more room for images and logs) | Images + MySQL data + logs |
| IAM instance profile | None | The app does not call AWS APIs |

**Instance type thinking.** Docker Engine itself is light, but `mysql:8.0` plus the Python image
plus build cache can use about 1 GB. On a 1 GB instance the kernel's OOM killer may kill `mysqld`,
which shows up as a restarting container (issue 12 in `TROUBLESHOOTING.md`). Options, in order of
preference: use `t3.small` (2 GB); or stay on the free tier and add a 2 GB swap file (section 9.4);
or stay on the free tier and accept that the first build and MySQL start will be slow.

### 9.2 Security group

One security group attached to the instance, with these inbound rules:

| Type | Protocol | Port range | Source | Why |
|---|---|---|---|---|
| SSH | TCP | 22 | **My IP** (or a `<your-ip>/32` placeholder) | Admin access |
| Custom TCP | TCP | 5000 | **My IP** (or `0.0.0.0/0` only temporarily for a public demo) | The Flask app |
| — | — | 3306 | **never added** | MySQL must not be reachable from the internet |

Outbound rules: leave the default "allow all" — the instance needs outbound HTTPS to reach
Ubuntu's apt mirrors, `download.docker.com`, Docker Hub and PyPI, and outbound DNS.

> **Common mistake:** adding port 3306 "just to test with a GUI client". That exposes the
> database to the internet and defeats the network design. To inspect MySQL, use `docker compose
> exec mysql mysql -u root -p` on the instance (section 15.3), or tunnel over SSH:
> `ssh -i <key.pem> -L 3307:localhost:3306 ubuntu@<EC2_PUBLIC_IP>` would only work if the port
> were published on the host, so I simply use `docker exec`.

### 9.3 Connecting through SSH

```bash
# On the machine that holds the downloaded key (Linux/macOS, or Git Bash/WSL on Windows)
chmod 400 <key-pair-name>.pem
ssh -i <key-pair-name>.pem ubuntu@<EC2_PUBLIC_IP>
```

On Windows PowerShell the same `ssh` command works (the `chmod` step is not needed if Windows
already restricts the key file's permissions; if OpenSSH complains "permissions are too open", fix
the file's ACL in `icacls` or move the key to a private folder).

The default user for Ubuntu AMIs is `ubuntu`, and it has passwordless `sudo`.

### 9.4 Updating Ubuntu and basic preparation

```bash
# 1. Update package lists and installed packages
sudo apt-get update
sudo apt-get upgrade -y

# 2. Small tools I use during the project (git and unzip optional)
sudo apt-get install -y git curl ca-certificates

# 3. Check the basics
lsb_release -a          # Ubuntu 24.04 LTS / 22.04 LTS
uname -m                # x86_64 or aarch64
free -m                 # RAM in MB
df -h /                 # free disk space (want several GB free)
```

Optional swap file, only needed on a 1 GB instance (MySQL 8 is happier with headroom):

```bash
sudo fallocate -l 2G /swapfile
sudo chmod 600 /swapfile
sudo mkswap /swapfile
sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
free -m                 # Swap total should now show ~2048
```

### 9.5 Getting the project onto the instance

The project is published at <https://github.com/NekoChongus/devops-portfolio>. The simplest way to
get it onto the instance is to clone the public repository:

```bash
sudo apt-get install -y git
git clone https://github.com/NekoChongus/devops-portfolio.git
cd devops-portfolio/01-docker
```

Because the repository is public, cloning needs no GitHub credentials. (`.env` is ignored by Git,
so the clone has no secrets in it; you create `.env` on the instance in the next sections.)

If you would rather copy the working folder directly from your laptop (for example before a change
is pushed), run these from the folder that contains `01-docker` instead:

```bash
# Create the target folder on the instance first
ssh -i <key-pair-name>.pem ubuntu@<EC2_PUBLIC_IP> "mkdir -p ~/devops-portfolio"

# Copy the project (no .env exists in the folder, so no secrets are copied)
scp -i <key-pair-name>.pem -r ./01-docker ubuntu@<EC2_PUBLIC_IP>:~/devops-portfolio/
```

Verify the files and their line endings on the instance (the scripts must be LF, not CRLF):

```bash
cd ~/devops-portfolio/01-docker
ls -la
file scripts/install-docker.sh         # expect "Bourne-Again shell script, ASCII text executable", not "with CRLF line terminators"
chmod +x scripts/*.sh                  # scp may not preserve the executable bit
```

If you copied the files from Windows and see `\r` line endings, convert them once on the
instance: `sed -i 's/\r$//' scripts/*.sh Dockerfile docker-compose.yml .env.example app.py requirements.txt templates/index.html`.

### 9.6 Cost and teardown reminder

An EC2 instance bills while it is running. Stopping it keeps the EBS volume (small charge) and the
Docker volume; **terminating** it deletes the root EBS volume (and with it the MySQL volume)
unless "Delete on termination" was disabled. When I finish practising I stop or terminate the
instance and check that no Elastic IP is left unattached. Section 20.4 has the checklist.

---

## 10. Docker Installation

### 10.1 Why the official Docker repository

Ubuntu's own `docker.io` package lags behind and does not ship the Compose V2 plugin in the same
way. Docker's official apt repository (`download.docker.com/linux/ubuntu`) provides current
`docker-ce`, `docker-ce-cli`, `containerd.io`, `docker-buildx-plugin` and `docker-compose-plugin`
that are tested together. Docker's packages conflict with the distro ones, so the script removes
`docker.io`, `docker-compose`, `containerd`, `runc` and friends when `docker-ce` is not already
installed.

### 10.2 What `scripts/install-docker.sh` does

```bash
sudo bash scripts/install-docker.sh

# If you would rather manage group membership yourself:
sudo SKIP_DOCKER_GROUP=1 bash scripts/install-docker.sh
```

Step by step:

1. **Pre-flight checks** — must run as root (`sudo`), `/etc/os-release` must say `ubuntu`, reads
   the codename (`jammy`, `noble`, ...), accepts only `amd64` or `arm64`.
2. **Base tools** — `apt-get update`, installs `ca-certificates`, `curl`, `gnupg`. Uses
   `DPkg::Lock::Timeout=120` because a fresh instance often runs `unattended-upgrades` at first
   boot and holds the apt lock.
3. **Remove conflicting distro packages** — only when `docker-ce` is not already installed; each
   package is removed only if present. Re-running the script leaves a working Docker alone.
4. **Add Docker's apt repository** — downloads the GPG key to `/etc/apt/keyrings/docker.asc`
   (skipped if already there, permissions set to world-readable) and writes
   `/etc/apt/sources.list.d/docker.list` pinned with `signed-by=` and the correct
   architecture/codename.
5. **Install packages** — `docker-ce`, `docker-ce-cli`, `containerd.io`, `docker-buildx-plugin`,
   `docker-compose-plugin`.
6. **Enable and start** — `systemctl enable --now docker`, then confirms
   `systemctl is-active docker` before continuing.
7. **Verify** — prints `docker --version`, `docker compose version`, checks `docker info` and runs
   the `hello-world` container (as a warning, not a fatal error, if the registry is unreachable).
8. **Optional docker group** — adds the user who ran `sudo` (`SUDO_USER`) to the `docker` group if
   not already a member. Opt out with `SKIP_DOCKER_GROUP=1`.

The script uses `set -euo pipefail`, is safe to re-run, and every step checks existing state first.

### 10.3 What success looks like

```text
==> Preparing Docker installation on Ubuntu 24.04 (noble/amd64)
==> Installing prerequisites (ca-certificates, curl, gnupg)
...
==> Installing Docker Engine, CLI, containerd and Compose V2
...
==> Enabling and starting the Docker service
[ok] docker.service is active
==> Verifying the installation
Docker version 27.x.x, build ...
Docker Compose version v2.x.x
[ok] Docker daemon is reachable
[ok] hello-world test container ran successfully
[ok] Added ubuntu to the docker group
[warn] Log out and back in (or run 'newgrp docker') before running docker without sudo.
==> Docker installation complete
```

Exact version numbers depend on the day Docker publishes updates.

### 10.4 Verify the installation

```bash
# New sessions need the group change; in the current shell either log out/in or:
newgrp docker

docker --version
docker compose version
docker info | head -n 20
docker run --rm hello-world
```

If `hello-world` prints its greeting, the client, daemon, image pull and container start all work.

### 10.5 Docker group permissions and security

By default only `root` can talk to `/var/run/docker.sock`. Adding a user to the `docker` group
lets them run `docker` without `sudo`, which is convenient — and **equivalent to giving them
root**. A docker group member can start a container that mounts the host filesystem:

```bash
docker run --rm -v /:/host alpine chroot /host sh
```

So on a personal lab instance the group is fine; on a shared or production host, leave users out
of the group and run Docker commands through `sudo` (or use rootless Docker), and treat membership
like `sudo` access. The group change only applies to new login sessions — `newgrp docker` starts
a subshell with the new group in the current terminal.

### 10.6 Common mistakes

- Forgetting `sudo` → the script exits immediately with a clear `[fail]` message.
- Running Docker in the same SSH session right after install → `permission denied ... docker.sock`;
  log out and back in or run `newgrp docker`.
- Mixing Ubuntu's `docker.io` with Docker's `docker-ce` → version conflicts; the script handles
  this, but do not install `docker.io` afterwards.
- Scripts with CRLF line endings → `/bin/bash^M: bad interpreter`; strip `\r` (section 9.5).
- `hello-world` failing on a restricted network does not mean Docker is broken; retry later.

---

## 11. Dockerfile Explanation

### 11.1 The file

```dockerfile
# syntax=docker/dockerfile:1
FROM python:3.13-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app

RUN groupadd --system appuser \
    && useradd --system --gid appuser --no-create-home --shell /usr/sbin/nologin appuser

COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt

COPY --chown=appuser:appuser app.py ./
COPY --chown=appuser:appuser templates ./templates

USER appuser

EXPOSE 5000

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:5000/health', timeout=3)"]

CMD ["gunicorn", \
     "--bind", "0.0.0.0:5000", \
     "--workers", "2", \
     "--timeout", "30", \
     "--access-logfile", "-", \
     "--error-logfile", "-", \
     "app:app"]
```

(The real file has the same instructions with comments explaining each one. The comments were
removed above only to keep this excerpt short.)

### 11.2 Line-by-line

| Instruction | What it does | Why I wrote it this way |
|---|---|---|
| `# syntax=docker/dockerfile:1` | Selects the current Dockerfile frontend | Up-to-date syntax and features on BuildKit |
| `FROM python:3.13-slim` | Base image: Python 3.13 on slim Debian | Matches the app's Python version. Slim is much smaller than the full image. Debian gives glibc, so `cryptography` installs from a prebuilt wheel without a compiler (Alpine/musl often means compiling) |
| `ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1` | No `.pyc` files; Python output not buffered | Keeps the image clean and makes logs appear immediately in `docker logs` |
| `WORKDIR /app` | Working directory for later instructions and for the container process | Gunicorn's `app:app` resolves `app.py` from here; `COPY` targets land here |
| `RUN groupadd ... && useradd ...` | Creates a system user `appuser` with no home and no login shell | The application has no reason to run as root |
| `COPY requirements.txt ./` then `RUN pip install --no-cache-dir -r requirements.txt` | Installs dependencies in their own layer | Docker caches this layer. Editing `app.py` does not reinstall packages; only a change to `requirements.txt` invalidates it. `--no-cache-dir` shrinks the image |
| `COPY --chown=appuser:appuser app.py ./` | Copies the application | `--chown` sets ownership in one step so the files are readable by `appuser` |
| `COPY --chown=appuser:appuser templates ./templates` | Copies the HTML template | Flask looks for `templates/index.html` relative to the app; missing templates produce a 500 `TemplateNotFound` error, not a startup crash, so this line must not be forgotten |
| `USER appuser` | Switches the container process to the unprivileged user | If the app is compromised, the attacker inherits only `appuser`'s rights, not root inside the container |
| `EXPOSE 5000` | Documents the port; **does not publish it** | Publishing happens at `docker run -p` or Compose `ports:` |
| `HEALTHCHECK ...` | Every 30s, after a 10s grace period, runs Python's `urllib` against `http://127.0.0.1:5000/health` | `python:3.13-slim` has no `curl` or `wget`, but it has Python, so the check needs no extra package. 3 failures mark the container `unhealthy` |
| `CMD ["gunicorn", ...]` | PID 1 in the container | See the options below |

Gunicorn options:

| Option | Value | Meaning |
|---|---|---|
| (target) | `app:app` | Module `app.py`, Flask object `app` |
| `--bind` | `0.0.0.0:5000` | Listen on all interfaces in the container, not just loopback — otherwise the host port mapping could not reach it |
| `--workers` | `2` | Two worker processes; enough for a lab instance and shows that the app is stateless |
| `--timeout` | `30` | Kill and replace a worker stuck longer than 30s |
| `--access-logfile -` | stdout | Access logs show up in `docker logs` |
| `--error-logfile -` | stdout | Errors show up in `docker logs` (otherwise they go to a file inside the container) |

Debug mode is never enabled: the image does not run `python app.py` or `flask run`, and Compose
does not set `FLASK_DEBUG`. Flask's interactive debugger allows code execution from the browser
and must not be exposed on a server.

### 11.3 `.dockerignore`

Before building, Docker sends the **build context** (this directory) to the daemon. `.dockerignore`
keeps it small and clean:

| Pattern | Effect |
|---|---|
| `.git`, `.gitignore`, `.gitattributes` | No repository metadata in the context |
| `*.md`, `docs/`, `scripts/` | Docs and helper scripts are not needed at runtime |
| `.env`, `.env.*`, `!.env.example` | **Real secrets never enter the build context or an image layer** |
| `docker-compose.yml`, `Dockerfile`, `.dockerignore` | Not needed inside the image |
| `__pycache__/`, `*.py[cod]`, `.venv/`, `venv/`, `*.log`, `mysql-data/` | Local artefacts and logs |

Nothing the Dockerfile copies (`app.py`, `requirements.txt`, `templates/`) is excluded — a
mistake there produces a `COPY failed: file not found ... excluded by .dockerignore` error.

### 11.4 Could this be smaller?

Alpine would be smaller but would likely compile wheels at build time (slower builds, build
dependencies to remove). A multi-stage build with `pip install --prefix` is a possible future
optimisation (section 22). For this project `python:3.13-slim` is the balance of simplicity,
reliability and size. The image is portable to Kubernetes as-is: one process, config from the
environment, non-root, documented port and health endpoint.

---

## 12. Image Building

### 12.1 What `docker build` actually does

1. The CLI packs the build context (everything not excluded by `.dockerignore`) and sends it to
   the daemon.
2. BuildKit executes each Dockerfile instruction as a layer. It first looks for a cached layer
   with the same parent layer and the same instruction; on a hit it reuses it.
3. For layers that miss, it runs the instruction: pulls the base image, runs `apt`/`groupadd`/
   `pip install`, copies files.
4. The result is tagged (`name:tag`) in the local image store and listed by `docker images`.

Layers are read-only and stacked. Because `requirements.txt` is copied before the code, the slow
`pip install` layer stays cached when only `app.py` or the template changes.

### 12.2 Building the image

```bash
cd devops-portfolio/01-docker

# Recommended: the script resolves the project root itself, so it works from any directory
bash scripts/build-image.sh

# Custom name/tag (for example for Docker Hub later)
IMAGE_NAME=<dockerhub-username>/flask-mysql-app IMAGE_TAG=1.0.0 bash scripts/build-image.sh

# Or call Docker directly from the project root
docker build -t flask-mysql-app:1.0.0 .
```

The script (`scripts/build-image.sh`):

- defaults to `IMAGE_NAME=flask-mysql-app` and `IMAGE_TAG=1.0.0` (overridable with environment
  variables);
- checks that `docker` exists and the daemon is reachable, with a hint about the daemon and the
  `docker` group if not;
- checks that `Dockerfile`, `requirements.txt`, `app.py` and `templates/index.html` exist;
- runs `docker build -t "${IMAGE_NAME}:${IMAGE_TAG}" -f <root>/Dockerfile <root>`;
- confirms the image exists with `docker image inspect` and prints its size and a "next steps"
  message.

### 12.3 What to expect

```text
==> Building flask-mysql-app:1.0.0 from /home/ubuntu/devops-portfolio/01-docker
[+] Building 42.3s (14/14) FINISHED
 => [internal] load build definition from Dockerfile
 => [internal] load metadata for docker.io/library/python:3.13-slim
 => [1/6] FROM docker.io/library/python:3.13-slim
 => [2/6] RUN groupadd --system appuser && useradd ...
 => [3/6] COPY requirements.txt ./
 => [4/6] RUN pip install --no-cache-dir -r requirements.txt
 => [5/6] COPY --chown=appuser:appuser app.py ./
 => [6/6] COPY --chown=appuser:appuser templates ./templates
 => exporting to image
[ok] Built flask-mysql-app:1.0.0 (xx MB compressed)

REPOSITORY        TAG     IMAGE ID       SIZE      CREATED
flask-mysql-app   1.0.0   <image-id>     xx MB     ...
```

A second build with no changes finishes almost instantly (all layers cached). After editing only
`app.py`, only the last `COPY` layer and the metadata are rebuilt.

### 12.4 Verify the image before running the full stack

```bash
docker images flask-mysql-app
docker image inspect flask-mysql-app:1.0.0 --format '{{.Size}} bytes, cmd={{json .Config.Cmd}}'

# Does the image contain the app and the template, owned by appuser, under /app?
docker run --rm flask-mysql-app:1.0.0 sh -c 'pwd && ls -la && ls -la templates && id'

# Does the module import with the pinned dependencies? (no MySQL needed for this)
docker run --rm flask-mysql-app:1.0.0 python -c "import app; print('import ok', app.app.name)"
```

Expected: `/app`, a listing including `app.py` and `templates`, `uid=... (appuser)`, and
`import ok app`. The import opens no database connection because `DB_CONFIG` is just a dict.

### 12.5 Tagging conventions

An image reference is `[registry/][namespace/]name[:tag]`. A tag is a human-readable pointer to an
image ID; **if no tag is given Docker uses `latest`**, which makes it impossible to tell versions
apart. I avoid that.

| Situation | Reference | Note |
|---|---|---|
| Local build for this project | `flask-mysql-app:1.0.0` | No registry prefix = local / Docker Hub |
| Docker Hub | `<dockerhub-username>/flask-mysql-app:1.0.0` | Namespace is my Docker Hub username |
| Future private registry | `<registry-host>/<project>/flask-mysql-app:<tag>` | Same image, different registry (ECR later) |

How I choose the tag (semantic-version style, `MAJOR.MINOR.PATCH`):

| Change | Example | Tag example |
|---|---|---|
| First working version | initial deployment | `1.0.0` |
| Bug fix, same config | fix a template typo | `1.0.1` |
| New feature or dependency, still backwards compatible | add a new route | `1.1.0` |
| Breaking change (env var renamed, endpoint changed) | rename `MYSQL_DB` | `2.0.0` |

Rules I follow: never retag a published version; every meaningful change gets a new tag; the same
tag is used for the local build, Docker Hub and later in Kubernetes manifests so I can always say
which image is running. A `latest` tag can be pushed as an extra convenience, never as the only
tag.

### 12.6 Common mistakes

- Building from the wrong directory (`COPY` cannot find `app.py`).
- Forgetting `--no-cache-dir` or copying the whole folder before `pip install`, so every code edit
  reinstalls dependencies.
- Editing the image's files by hand with `docker exec` — changes vanish when the container is
  recreated; everything belongs in the Dockerfile.
- Assuming `docker compose up -d` rebuilds after a code change — it reuses the existing image
  until you add `--build` (or rebuild with the script).

---

## 13. Container Creation

### 13.1 From image to container

`docker run` creates a container from an image and starts its `CMD` as PID 1. Creating a
container means: adding a writable layer on top of the read-only image layers, creating a network
namespace and attaching it to a network, mounting any volumes, setting the environment variables
from `-e`, and applying the restart policy and health check. With `-d` the command returns
immediately and the container runs in the background under a name I choose.

### 13.2 The manual workflow: what `scripts/run-container.sh` does

I wanted to see the primitives Compose normally hides, so the manual workflow is a script that
runs the same steps I would type:

1. Checks `docker` and the daemon are reachable, reads `.env` (without `source`-ing it), and
   refuses to continue if a required variable is missing or still a placeholder.
2. Checks the image `${IMAGE_NAME}:${IMAGE_TAG}` exists.
3. Creates the user-defined bridge network `flask-net` if missing.
4. Creates the MySQL container `mysql-db` if missing (no published port, named volume
   `flask-mysql-data`, environment from `.env`, health check).
5. Polls `docker inspect` until MySQL reports `healthy` (up to 180 s; prints the last log lines
   and stops if it turns `unhealthy`).
6. Recreates the stateless Flask container `flask-app` on `flask-net` with `-p
   ${APP_PORT}:5000`, `MYSQL_HOST=mysql-db` and the credentials from `.env`.
7. Polls until the Flask container reports `healthy` (up to 90 s) and, if `curl` is available,
   prints the `/health` response.
8. Prints the URLs and the next commands.

Run it from the project root after building the image:

```bash
bash scripts/build-image.sh
bash scripts/run-container.sh
```

On a re-run, an existing `mysql-db` container is reused and its data is kept; only `flask-app` is
recreated. That also means an existing `mysql-db` keeps the credentials it was **first created
with** — editing `.env` afterwards does not change the database user (see
[`TROUBLESHOOTING.md` issue 7](TROUBLESHOOTING.md#issue-7-mysql-authentication-failure)).

### 13.3 The `docker run` commands underneath

This is what the script runs, with values from `.env` shown as placeholders. Do not paste real
passwords on the command line — they end up in your shell history; the script reads them from
`.env` instead.

```bash
# 1. Network and volume (creating them is idempotent; the script checks first)
docker network create --driver bridge flask-net
docker volume create flask-mysql-data

# 2. MySQL 8.0 - note: NO "-p" flag, so port 3306 is not published on the host
docker run -d \
  --name mysql-db \
  --network flask-net \
  --restart unless-stopped \
  -e MYSQL_ROOT_PASSWORD="<from .env>" \
  -e MYSQL_DATABASE="appdb" \
  -e MYSQL_USER="appuser" \
  -e MYSQL_PASSWORD="<from .env>" \
  -v flask-mysql-data:/var/lib/mysql \
  --health-cmd 'mysqladmin ping -h 127.0.0.1 -u root -p"$MYSQL_ROOT_PASSWORD" --silent' \
  --health-interval 10s --health-timeout 5s --health-retries 10 --health-start-period 30s \
  mysql:8.0

# 3. Flask application image - wait for MySQL before starting this one
docker run -d \
  --name flask-app \
  --network flask-net \
  --restart unless-stopped \
  -p 5000:5000 \
  -e MYSQL_HOST=mysql-db \
  -e MYSQL_PORT=3306 \
  -e MYSQL_USER=appuser \
  -e MYSQL_PASSWORD="<from .env>" \
  -e MYSQL_DB=appdb \
  flask-mysql-app:1.0.0
```

| Flag | What it does | Why it matters here |
|---|---|---|
| `-d` | Detached: run in the background | The terminal stays usable; logs are read with `docker logs` |
| `--name` | Assigns a fixed container name | Network DNS resolves this name; commands address the container by it |
| `--network flask-net` | Attaches the container to the user-defined bridge | Enables name resolution; isolates the pair from other containers |
| `--restart unless-stopped` | Restarts the container on crash or host reboot, unless I stopped it | Survives a reboot of the EC2 instance |
| `-e NAME=value` | Environment variable for the process | Configuration and credentials; the app reads `MYSQL_*` |
| `-v flask-mysql-data:/var/lib/mysql` | Mounts a named volume at MySQL's data directory | Data survives container removal |
| `-p 5000:5000` | Publishes host port 5000 to container port 5000 | Only the web tier is reachable from outside |
| `--health-*` | Inline health check for `docker run` | `docker ps` shows `(healthy)`; the script waits for it |

### 13.4 Port mapping

```text
Browser on the internet
  -> EC2 public IP : 5000            (security group must allow it)
  -> host interface 0.0.0.0 : 5000   (Docker publishes the port here)
  -> container flask-app : 5000      (Gunicorn binds 0.0.0.0:5000)
```

`-p ${APP_PORT}:5000` maps **host** port `${APP_PORT}` (default 5000 from `.env`) to the
**container** port 5000. The container port is fixed by Gunicorn's `--bind` and `EXPOSE`; only the
host side is configurable. `EXPOSE 5000` in the Dockerfile alone publishes nothing — without `-p`
or Compose `ports:` nothing outside the Docker networks can reach Gunicorn.

### 13.5 Everyday container commands

```bash
docker ps                                              # running containers, ports, health
docker ps -a                                           # including stopped ones
docker logs -f --tail=50 flask-app                     # follow the app's stdout
docker logs --tail=50 mysql-db
docker inspect flask-app --format '{{.State.Status}} health={{if .State.Health}}{{.State.Health.Status}}{{end}} restarts={{.RestartCount}}'
docker stop flask-app                                  # graceful stop
docker start flask-app
docker restart flask-app
docker rm flask-app                                    # remove (it must be stopped); adds a fresh start next time
docker rm -f flask-app                                 # force remove a running container
docker exec -it flask-app sh                           # shell inside the running container
docker port flask-app                                  # show port mappings
```

Stopping and removing a container is not the same as removing its volume. `docker rm -f mysql-db`
leaves `flask-mysql-data` intact; the next container with the same `-v` mount finds the data.

### 13.6 Verify the manual deployment

```bash
docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'   # both Up, mysql healthy, only flask publishes a port
curl -s http://127.0.0.1:5000/health                               # {"status":"ok"}
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:5000/    # 200
```

### 13.7 Common mistakes

- Using `MYSQL_HOST=localhost` in the Flask container (section 6.7).
- Publishing MySQL with `-p 3306:3306` "to test it" — that exposes the database to the host and,
  on EC2 with an open security group, to the internet.
- Starting Flask before MySQL is healthy; MySQL exits or refuses connections during first init.
- Running the manual script and Compose at the same time (port 5000 clash, two different volumes).
- Typing real passwords into `docker run -e ...` by hand: they end up in shell history (and are
  visible in the process list while the command runs). `scripts/run-container.sh` reads them from
  `.env` instead; anyone who can run `docker inspect` can still read container environment
  variables, which is another reason the database is only reachable on a private network and the
  host is treated as trusted.

---

## 14. Docker Networking

### 14.1 Three separate network questions

| Question | Answer in this project |
|---|---|
| How does the browser reach Flask? | Host port `${APP_PORT}` (5000) is published on the EC2 host by `-p` / `ports:`; the security group allows it |
| How does Flask reach MySQL? | They share a **user-defined bridge network**; Docker's embedded DNS resolves `mysql` / `mysql-db` to the MySQL container's IP on port 3306 |
| How is MySQL protected? | It has **no published port**. Only containers on the network can reach it |

### 14.2 Creating the custom bridge network

```bash
docker network create --driver bridge flask-net      # manual workflow (inside run-container.sh)
docker network ls                                    # flask-net, bridge, host, none, ...
docker network inspect flask-net
```

Compose declares the same thing as a top-level `networks:` entry; it creates
`flask-mysql-app_app-network` the first time a container needs it.

What a user-defined bridge adds over the default `bridge` network:

- **Embedded DNS at 127.0.0.11** — containers resolve each other by container name or Compose
  service name (and any network aliases).
- **Isolation** — only containers attached to this network can talk to each other; other
  containers on the host are not members.
- **Forward and reverse DNS** on the network for container names.

### 14.3 Container DNS in practice

```bash
# Manual workflow: container name "mysql-db" resolves from inside flask-app
docker exec flask-app python -c "import socket; print(socket.gethostbyname('mysql-db'))"
# -> e.g. 172.18.0.2

# Compose: service name "mysql" resolves from inside the flask service
docker compose exec flask python -c "import socket; print(socket.gethostbyname('mysql'))"

# Is port 3306 actually reachable on that name?
docker compose exec flask python -c "import socket; s=socket.create_connection(('mysql',3306),3); print('reachable'); s.close()"
```

So the value of `MYSQL_HOST` is not an IP address and not `localhost`; it is a name that the
platform's DNS resolves:

- Compose: `MYSQL_HOST=mysql` (service name).
- Manual script: `MYSQL_HOST=mysql-db` (container name passed to `--name`).

Hard-coding the container's IP would break every time the container is recreated, because a
recreated container gets a new IP on the bridge.

### 14.4 The database is never exposed

```bash
docker compose ps            # PORTS column shows only the flask service's 0.0.0.0:5000->5000/tcp
sudo ss -lntp | grep -E ':(5000|3306)\b'    # 5000 appears (docker-proxy), 3306 does not
```

From the internet, `http://<EC2_PUBLIC_IP>:3306` therefore cannot connect, even if someone opens
the security group: nothing listens on that port on the instance. To reach MySQL from the
instance I use `docker compose exec mysql ...` instead of publishing a port.

### 14.5 Waiting for MySQL: health checks + `depends_on`

Starting order is not enough: a MySQL container is "started" long before it accepts connections
(first start initialises the data directory). Both workflows therefore wait for the **health
check**:

- Compose:

  ```yaml
  depends_on:
    mysql:
      condition: service_healthy
  ```

  The short `depends_on: [mysql]` form only starts MySQL first; the long form with
  `service_healthy` waits until `mysqladmin ping` has passed `retries` times.
- Manual script: a loop polls `docker inspect -f '{{.State.Health.Status}}' mysql-db` every 3
  seconds until it returns `healthy`.

If MySQL becomes unhealthy later, Compose does not stop Flask; the app returns 500 on `/` and
`/submit` until MySQL is back, while `/health` keeps answering (because it does not touch the
database). Relevant troubleshooting entries: issues 6, 9 and 12.

### 14.6 Common mistakes

- Connecting containers only to the default `bridge` network → names do not resolve.
- Setting `MYSQL_HOST=mysql` in the manual workflow (there is no service called `mysql`; the
  container is `mysql-db`) or vice versa.
- Publishing MySQL's port on the host "so I can inspect it" → security hole; use `docker exec`.
- Assuming `docker compose exec` containers have the host's `/etc/hosts` or the host's localhost —
  they do not.
- Choosing a network name in `.env` that does not exist: the scripts create only `flask-net`, and
  Compose uses the network declared in the YAML.

---

## 15. MySQL Setup

### 15.1 Image choice

I use the official `mysql:8.0` image (not `mysql` or `mysql:latest`). Pinning the major version
keeps the server behaviour — authentication plugin, SQL modes, system variables — predictable;
MySQL 8.4 and 9.x changed defaults in ways this app does not need to deal with. The image is
maintained by Oracle/MySQL and its entrypoint handles first-time initialisation.

### 15.2 Environment variables and first-start initialisation

| Variable | Required | What the image does with it | Notes |
|---|---|---|---|
| `MYSQL_ROOT_PASSWORD` | Yes (unless other root options are used) | Sets the `root@localhost` password | Used by the health check and by admin commands via `docker exec`; never passed to Flask |
| `MYSQL_DATABASE` | Optional (we set it) | Creates the database on first init | Comes from `MYSQL_DB` in `.env` |
| `MYSQL_USER` + `MYSQL_PASSWORD` | Optional (we set both) | Creates a non-root user and grants it all privileges on `MYSQL_DATABASE` | Comes from `.env`; the image refuses `MYSQL_USER=root` |
| `MYSQL_ROOT_HOST` | Not set | Would allow root from other hosts | Deliberately unset; root stays local to the container |

The important rule: **these variables are only used when the data directory is empty.** On a
brand-new volume the entrypoint starts a temporary server, runs the initialisation (root password,
database, user, grants), stops it, and then starts the real server. From then on the data
directory is the source of truth; changing `.env` later changes what Flask sends, not what MySQL
expects — one of the most common causes of `Access denied` (issue 7 in `TROUBLESHOOTING.md`).

The application user is created as `'appuser'@'%'`: the Flask container connects from another IP
on the Docker network, so a `localhost`-only user would not work.

### 15.3 Persistent storage

```yaml
volumes:
  - mysql_data:/var/lib/mysql
```

```bash
# manual workflow
-v flask-mysql-data:/var/lib/mysql
```

`/var/lib/mysql` is where MySQL keeps its data files, binary logs and grants tables. Mounted on a
named volume, that directory outlives the container. The volume is created on first use; its name
is `flask-mysql-app_mysql_data` in Compose (project prefix + volume name) and `flask-mysql-data`
in the manual workflow.

| Action | Data |
|---|---|
| `docker compose restart mysql` / `docker restart mysql-db` | Kept |
| `docker compose down` / `docker rm -f mysql-db` | Kept |
| `docker compose down -v` | **Deleted** |
| `docker volume rm ...` / `bash scripts/cleanup.sh --volumes` | **Deleted** |
| Terminating the EC2 instance and deleting the EBS volume | **Deleted** |

### 15.4 Health check

```yaml
healthcheck:
  test: ["CMD-SHELL", 'mysqladmin ping -h 127.0.0.1 -u root -p"$$MYSQL_ROOT_PASSWORD" --silent']
  interval: 10s
  timeout: 5s
  retries: 10
  start_period: 30s
```

- `mysqladmin ping` returns success when the server is accepting connections. It is run from
  inside the container, where the `MYSQL_ROOT_PASSWORD` variable exists.
- `$$` is how Compose writes a literal `$`: it becomes `$MYSQL_ROOT_PASSWORD`, expanded by the
  shell inside the container at check time. With a single `$`, Compose would substitute the value
  into the YAML file itself.
- `start_period: 30s` gives first-time initialisation time before failures count; `retries: 10`
  with a 10s interval allows up to ~100s after that.
- The manual script passes the same command and timings as `--health-cmd` and `--health-*` flags.

### 15.5 `docker exec`: running commands inside a container

`docker exec <container> <command>` starts an additional process inside an already-running
container. It shares that container's filesystem, network namespace and environment variables.
`-i` keeps stdin attached and `-t` allocates a pseudo-terminal; together `-it` gives an
interactive shell or client.

```bash
docker exec -it mysql-db bash          # shell inside MySQL container (manual workflow)
docker exec -it mysql-db mysql -u root -p
docker compose exec mysql mysql -u root -p        # same for the Compose stack
docker compose exec mysql sh -c 'mysql -u "$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE"'
```

- The password prompt appears after the command; type the root password from `.env` (it is not
  echoed).
- `docker compose exec` addresses the service by name (`mysql`, `flask`) and resolves the
  container for me.
- `exec` works only while the container runs; for a stopped/failed container use
  `docker compose run --rm mysql sh` or `docker run --rm -it mysql:8.0 bash`.
- Changes made with `exec` inside the container are ephemeral if the container is recreated; they
  are fine for inspecting and querying, not for "fixing" a deployment.

### 15.6 Verifying the database and the `messages` table

Inside the `mysql>` prompt:

```sql
SHOW DATABASES;                               -- appdb should be listed
USE appdb;
SHOW TABLES;                                  -- messages appears after the app's first request
DESCRIBE messages;                            -- id INT AUTO_INCREMENT PRIMARY KEY, message TEXT
SELECT * FROM messages ORDER BY id DESC;      -- the messages submitted from the page
SELECT user, host, plugin FROM mysql.user;    -- root@localhost, appuser@%
```

Non-interactively:

```bash
docker compose exec mysql sh -c 'mysql -u "$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE" -e "SHOW TABLES; DESCRIBE messages; SELECT * FROM messages ORDER BY id DESC;"'
```

If `SHOW TABLES` is empty on a fresh database: that is expected until the app has handled its
first `/` or `/submit` request, because `app.py` creates the table in `ensure_db()`. Open the page
once or submit a test message, then run the query again.

### 15.7 Backup and restore

```bash
# Dump the app database to a host file (the container's env supplies the password)
docker compose exec -T mysql sh -c 'exec mysqldump -u root -p"$MYSQL_ROOT_PASSWORD" "$MYSQL_DATABASE"' > backup-$(date +%F).sql

# Restore
docker compose exec -T mysql sh -c 'exec mysql -u root -p"$MYSQL_ROOT_PASSWORD" "$MYSQL_DATABASE"' < backup-2026-12-30.sql
```

The dump contains the data; keep backup files out of Git.

### 15.8 Common mistakes

- Hard-coding passwords in `docker-compose.yml` or a Dockerfile instead of `.env` (not done here).
- Expecting changed `MYSQL_*` values to apply to an existing volume (they do not).
- Creating a `MYSQL_USER` called `root` — the entrypoint refuses it.
- Using empty or placeholder passwords on a machine reachable from the internet.
- Publishing 3306 to use a desktop SQL client; use `docker exec` instead.
- Assuming "container running" means "database ready"; check `(healthy)` in `docker ps`.

---

## 16. DockerHub Integration

I have not created a Docker Hub repository or pushed anything yet. The steps below are the runbook
I will follow; usernames, repository names and tokens are placeholders.

### 16.1 Create the account and repository

1. Sign in at `https://hub.docker.com` with `<dockerhub-username>`.
2. **Account settings → Security → New Access Token**: create a token named e.g.
   `ec2-01-docker`, scope *Read & Write*, copy it once and keep it in a password manager.
3. **Repositories → Create repository**: name `flask-mysql-app`, visibility public (or private if
   I do not want the image to be pullable without login).

The repository name must match the image name after the username: `<dockerhub-username>/flask-mysql-app`.

### 16.2 Log in securely

```bash
# Prompts for username and password/token; paste the access token as the password
docker login -u <dockerhub-username>

docker info | grep -i username        # shows who is logged in
```

- Use the access token, not the account password.
- Never put the token in `.env`, a script, a Dockerfile or a commit. `docker login` stores it in
  `~/.docker/config.json` (base64, not encrypted) — treat that file as a secret as well and do
  not copy it into a repository.
- Avoid `docker login --password ...` on the command line; it ends up in shell history.
- When finished on a shared machine: `docker logout`.

### 16.3 Tag and push

```bash
# Option A: retag the existing image (same layers, new name)
docker tag flask-mysql-app:1.0.0 <dockerhub-username>/flask-mysql-app:1.0.0

# Option B: build directly with the Hub name using the project script
IMAGE_NAME=<dockerhub-username>/flask-mysql-app IMAGE_TAG=1.0.0 bash scripts/build-image.sh

docker images | grep flask-mysql-app
docker push <dockerhub-username>/flask-mysql-app:1.0.0
```

The push uploads only the layers Docker Hub does not already have. The `mysql:8.0` image is not
pushed — it is an official image that Compose pulls from Docker Hub on the target machine.

### 16.4 Pull and run on another machine

On a second machine (with Docker installed and logged in if the repository is private):

```bash
docker pull <dockerhub-username>/flask-mysql-app:1.0.0
```

**With Compose and the project files** (e.g. a fresh EC2 instance):

```bash
# .env: set IMAGE_NAME=<dockerhub-username>/flask-mysql-app and IMAGE_TAG=1.0.0
docker compose pull                       # fetches the published image
docker compose up -d --no-build           # uses it; does not build from source
```

**With plain `docker run`** against an existing MySQL container on a network the new container can
join:

```bash
docker run -d --name flask-app --network <network-name> --restart unless-stopped \
  -p 5000:5000 \
  -e MYSQL_HOST=<mysql-dns-name> -e MYSQL_PORT=3306 \
  -e MYSQL_USER=appuser -e MYSQL_PASSWORD='<from your secret store>' -e MYSQL_DB=appdb \
  <dockerhub-username>/flask-mysql-app:1.0.0
```

Here `<mysql-dns-name>` is whatever resolves to MySQL on that network (`mysql` in Compose,
`mysql-db` in the manual workflow, an RDS endpoint later). The image is unchanged — only
environment variables differ, which is the point of keeping configuration outside the image.

### 16.5 Status and common mistakes

- **Status:** not pushed yet. Once pushed I will record the image reference here, e.g.
  `docker.io/<dockerhub-username>/flask-mysql-app:1.0.0`.
- `denied: requested access to the resource is denied` → the image name does not start with your
  username, or you are logged in as someone else (issue 11 in `TROUBLESHOOTING.md`).
- Pushing only `latest` → nobody can tell which code is running; push a version tag like `1.0.0`.
- Storing the access token in a file in this repository → it would end up in Git history; use a
  password manager and `docker login`.

---

## 17. Docker Compose Deployment

### 17.1 Why Compose

The manual workflow works, but it is a sequence of long commands I have to remember in the right
order. `docker-compose.yml` turns that into a declarative description of the desired state:
services, images, environment, networks, volumes, ports, health checks, restart policies. Compose
reads `.env` for values, creates the network and volumes with project-scoped names, starts MySQL
first and waits for it to become healthy, and gives me consistent commands (`ps`, `logs`, `exec`,
`down`) that act on the whole stack.

This file uses **Compose V2 syntax**: the CLI is `docker compose` (space, from
`docker-compose-plugin`), and there is no top-level `version:` key — it is obsolete in the Compose
Specification and newer Compose warns about it.

### 17.2 Reading `docker-compose.yml`

```yaml
name: flask-mysql-app

services:
  mysql:
    image: mysql:8.0
    environment:
      MYSQL_ROOT_PASSWORD: ${MYSQL_ROOT_PASSWORD:?set MYSQL_ROOT_PASSWORD in .env}
      MYSQL_DATABASE: ${MYSQL_DB:?set MYSQL_DB in .env}
      MYSQL_USER: ${MYSQL_USER:?set MYSQL_USER in .env}
      MYSQL_PASSWORD: ${MYSQL_PASSWORD:?set MYSQL_PASSWORD in .env}
    volumes:
      - mysql_data:/var/lib/mysql
    networks:
      - app-network
    healthcheck:
      test: ["CMD-SHELL", 'mysqladmin ping -h 127.0.0.1 -u root -p"$$MYSQL_ROOT_PASSWORD" --silent']
      interval: 10s
      timeout: 5s
      retries: 10
      start_period: 30s
    restart: unless-stopped

  flask:
    build:
      context: .
      dockerfile: Dockerfile
    image: ${IMAGE_NAME:-flask-mysql-app}:${IMAGE_TAG:-1.0.0}
    environment:
      MYSQL_HOST: mysql
      MYSQL_PORT: "3306"
      MYSQL_USER: ${MYSQL_USER:?set MYSQL_USER in .env}
      MYSQL_PASSWORD: ${MYSQL_PASSWORD:?set MYSQL_PASSWORD in .env}
      MYSQL_DB: ${MYSQL_DB:?set MYSQL_DB in .env}
    ports:
      - "${APP_PORT:-5000}:5000"
    depends_on:
      mysql:
        condition: service_healthy
    networks:
      - app-network
    healthcheck:
      test: ["CMD", "python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:5000/health', timeout=3)"]
      interval: 15s
      timeout: 5s
      retries: 5
      start_period: 15s
    restart: unless-stopped

volumes:
  mysql_data:

networks:
  app-network:
    driver: bridge
```

(The real file carries comments on every block; they are trimmed here for readability.)

| Part | What it does | Decision and reason |
|---|---|---|
| `name: flask-mysql-app` | Sets the Compose project name | Container, network and volume names get a stable prefix no matter which directory Compose runs from; `docker compose down` later finds the same project |
| `services.mysql.image: mysql:8.0` | Official MySQL image, pinned major version | Predictable behaviour |
| `services.mysql.environment` | `MYSQL_ROOT_PASSWORD`, `MYSQL_DATABASE`, `MYSQL_USER`, `MYSQL_PASSWORD` | The image's first-start initialisation variables. `MYSQL_DB` in `.env` is mapped to `MYSQL_DATABASE` because that is the name the official image expects |
| `${VAR:?message}` | Fails interpolation if `VAR` is unset or empty | Loud failure instead of a database started with an empty password (issue 10) |
| `services.mysql.volumes` | `mysql_data:/var/lib/mysql` | Named volume for persistence |
| `services.mysql.networks` | `app-network` | The only network MySQL is on |
| (no `ports:` on mysql) | Port 3306 is not published | Database reachable only from containers on `app-network` |
| `services.mysql.healthcheck` | `mysqladmin ping` with the root password; `$$` escapes `$` | Lets Flask wait for readiness, not just for container start (issue 6) |
| `services.flask.build` | `context: .`, `dockerfile: Dockerfile` | Builds the local Dockerfile |
| `services.flask.image` | `${IMAGE_NAME:-flask-mysql-app}:${IMAGE_TAG:-1.0.0}` | Gives the built image a name and tag; also lets it refer to a pulled image (`docker compose pull`) |
| `services.flask.environment` | `MYSQL_HOST: mysql` (service name), `MYSQL_PORT: "3306"`, credentials from `.env` | Names must match what `app.py` reads. `mysql` is resolved by Docker's embedded DNS |
| `services.flask.ports` | `"${APP_PORT:-5000}:5000"` | Publishes only the web tier; the container port stays 5000 |
| `services.flask.depends_on` | `mysql: condition: service_healthy` | Compose waits for the MySQL health check before starting Flask |
| `services.flask.healthcheck` | Python `urllib` request to `/health` | Compose-level health status for `docker compose ps` |
| `services.flask.restart` | `unless-stopped` on both services | Recovers from crashes and host reboots; a manual `stop`/`down` stays stopped |
| `volumes.mysql_data` | Declares the named volume | Without the top-level declaration Compose rejects the reference |
| `networks.app-network` | Declares a bridge network | User-defined network for DNS |
| (no `version:` key) | Compose V2 syntax | `version` is obsolete and ignored/warned about by modern Compose |

No `FLASK_DEBUG` variable is set anywhere: the deployment never runs Flask's debug server.

### 17.3 Setting up `.env`

```bash
cd devops-portfolio/01-docker
cp .env.example .env
openssl rand -hex 16      # generate a root password; run again for the app password
nano .env                 # paste the values, save
chmod 600 .env            # only my user can read the file
```

On Windows PowerShell: `Copy-Item .env.example .env` and edit with Notepad or VS Code.

Values to edit:

| Variable | What to put |
|---|---|
| `MYSQL_ROOT_PASSWORD` | Strong random value (e.g. from `openssl rand -hex 16`) |
| `MYSQL_PASSWORD` | A different strong random value |
| `MYSQL_DB` | `appdb` (fine to keep) |
| `MYSQL_USER` | `appuser` (fine to keep; not `root`) |
| `APP_PORT` | `5000` unless something already uses it |
| `IMAGE_NAME`, `IMAGE_TAG` | Keep `flask-mysql-app` / `1.0.0`, or `<dockerhub-username>/flask-mysql-app` when using Docker Hub |

Rules: `.env` is for this machine only; `.env.example` is the committed template with
placeholders; Compose reads `.env` from the directory containing `docker-compose.yml`; the scripts
read it from the project root; placeholders are never valid for the scripts (they refuse to run
while `replace_with_*` values are present).

### 17.4 Compose commands

```bash
# 1. Validate and inspect the resolved configuration (prints secrets - do not share)
docker compose config

# 2. Build the Flask image (name/tag from .env)
docker compose build

# 3. Start everything in the background
docker compose up -d
#    after changing code or Dockerfile:
docker compose up -d --build

# 4. Check status and health
docker compose ps                 # STATE "running", STATUS "(healthy)" for both

# 5. Follow logs (Ctrl+C stops following; containers keep running)
docker compose logs -f --tail=50
docker compose logs --tail=80 flask
docker compose logs --tail=80 mysql

# 6. Run a command inside a running service
docker compose exec flask sh
docker compose exec mysql mysql -u root -p

# 7. Stop and remove the stack
docker compose down               # removes containers + network; KEEPS the MySQL volume and the image
docker compose down -v            # DESTRUCTIVE: also deletes the MySQL volume -> all messages are lost
docker compose down --rmi all     # also removes the images used by the services (incl. mysql:8.0, re-pulled later)
```

> **`docker compose down -v` deletes data.** The `-v` flag removes the named volumes declared
> in the Compose file, including `flask-mysql-app_mysql_data`. Every message stored in MySQL is
> gone and the next `up` initialises a brand-new database from `.env`. I only use it when I
> genuinely want an empty database (for example after changing credentials on a lab database).

Two Compose subtleties worth knowing:

- `down --rmi local` removes only images that do **not** have a custom name set by an `image:`
  field. Our Flask image is named by `image: ${IMAGE_NAME:-...}:${IMAGE_TAG:-...}`, so to remove
  just that image use `docker image rm flask-mysql-app:1.0.0` or `bash scripts/cleanup.sh --images`.
- After editing `app.py` or `templates/index.html`, `docker compose up -d --build` rebuilds and
  recreates the Flask container with the new image. After editing only `.env`, `docker compose up
  -d` recreates the affected containers with the new environment. `docker compose restart` does
  not recreate containers and therefore does **not** apply new `.env` values.

### 17.5 Complete deployment on EC2 from zero

This is the full runbook, written so the whole stack can be rebuilt from a blank instance. It is
the sequence I followed on my own EC2 instance: install Docker, configure `.env`, then deploy with
Docker Compose. Step 0 is buying nothing: everything below happens on the single instance from
section 9.

```bash
# 0. From my laptop: copy the project to the instance
#    (alternative: clone the published repository on the instance, section 9.5)
ssh -i <key-pair-name>.pem ubuntu@<EC2_PUBLIC_IP> "mkdir -p ~/devops-portfolio"
scp -i <key-pair-name>.pem -r ./01-docker ubuntu@<EC2_PUBLIC_IP>:~/devops-portfolio/

# 1. Connect
ssh -i <key-pair-name>.pem ubuntu@<EC2_PUBLIC_IP>

# 2. Enter the project and fix permissions/line endings if they came from Windows
cd ~/devops-portfolio/01-docker
chmod +x scripts/*.sh

# 3. Install Docker Engine + Compose V2 (adds ubuntu to the docker group)
sudo bash scripts/install-docker.sh

# 4. Leave and re-enter the shell so the docker group applies (or run: newgrp docker)
exit
ssh -i <key-pair-name>.pem ubuntu@<EC2_PUBLIC_IP>
cd ~/devops-portfolio/01-docker

# 5. Create the local configuration
cp .env.example .env
openssl rand -hex 16        # root password
openssl rand -hex 16        # app user password
nano .env                   # paste them, save, Ctrl+O / Ctrl+X
chmod 600 .env

# 6. Build and start the stack
docker compose up -d --build

# 7. Wait until both services are healthy (MySQL first start can take ~30-60s)
docker compose ps

# 8. Verify from the instance
curl -s http://127.0.0.1:5000/health
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:5000/
```

Open `http://<EC2_PUBLIC_IP>:5000/` in the browser (the security group must allow TCP 5000 from
my IP), submit a message, reload, and it should still be there.

#### How the pieces connect — the full request path

```mermaid
flowchart TB
    browser["My browser<br/>http://EC2_PUBLIC_IP:5000/"]
    subgraph ec2["EC2 instance (Ubuntu)"]
        sg["Security group: inbound TCP 5000 from my IP (22 for SSH), no 3306"]
        subgraph host["Host network namespace"]
            published["0.0.0.0:5000 published by Docker<br/>(ports: APP_PORT:5000)"]
        end
        subgraph net["app-network (user-defined bridge)"]
            flask["flask container<br/>flask-mysql-app:1.0.0, user appuser<br/>Gunicorn 2 workers, :5000"]
            mysql["mysql container<br/>mysql:8.0, :3306 (not published)"]
        end
        vol[("volume flask-mysql-app_mysql_data<br/>mounted at /var/lib/mysql")]
    end
    browser -->|"1. HTTP :5000"| sg -->|"2. allow"| published
    published -->|"3. DNAT to container :5000"| flask
    flask -->|"4. PyMySQL to mysql:3306<br/>(DNS from 127.0.0.11)"| mysql
    mysql -->|"5. InnoDB files"| vol
```

| Step | Question from Phase 12 | Answer |
|---|---|---|
| 1-3 | How does the browser access the Flask application and how does EC2 forward traffic to the container? | The browser connects to the instance's public IP on port 5000. The security group allows it. Docker's port publishing on the host forwards `0.0.0.0:5000` to the container's port 5000, where Gunicorn listens. Nothing reaches MySQL from outside. |
| 4 | How does Flask communicate with MySQL? | PyMySQL connects to host `mysql` (Compose service name) on port 3306 as `appuser` with the password from `.env`, against database `appdb`. Docker's embedded DNS resolves `mysql` to the MySQL container's IP on `app-network`. |
| — | How does Docker networking connect the services? | Both services declare `networks: [app-network]`; Compose creates one user-defined bridge for the project. Same network = name resolution and reachability; MySQL has no published port. |
| 5 | How do MySQL volumes preserve data? | `/var/lib/mysql` is a named volume `flask-mysql-app_mysql_data`. Removing or recreating containers keeps it; only `down -v` or `volume rm` deletes it. |
| — | How to verify the application? | `/health` → `{"status":"ok"}`; `GET /` → 200 HTML including stored messages; `POST /submit` → JSON and the message appears after reload; `SELECT * FROM messages` in MySQL shows the row; a `down` + `up -d` cycle keeps the message; `ss -lntp` shows no 3306 (full checklist in section 18). |

### 17.6 Running locally

If Docker Desktop (Windows/macOS) or Docker Engine (Linux) is available on the development
machine, the same files work without EC2:

```powershell
# Windows PowerShell, from C:\Users\<you>\devops-portfolio\01-docker
Copy-Item .env.example .env
notepad .env                 # fill in real values, save
docker compose up -d --build
docker compose ps
curl.exe -s http://localhost:5000/health
```

```bash
# Linux / macOS
cp .env.example .env && $EDITOR .env
docker compose up -d --build
curl -s http://localhost:5000/health
```

The laptop did not have Docker installed while this project was written, so this is untested here
as well.

### 17.7 One workflow at a time

| Resource | Compose workflow | Manual workflow |
|---|---|---|
| Host port | `${APP_PORT}` (default 5000) | `${APP_PORT}` (default 5000) |
| Container names | `flask-mysql-app-flask-1`, `flask-mysql-app-mysql-1` | `flask-app`, `mysql-db` |
| Network | `flask-mysql-app_app-network` | `flask-net` |
| Volume | `flask-mysql-app_mysql_data` | `flask-mysql-data` |

If Compose is running, `scripts/run-container.sh` fails with "port is already allocated" (or the
reverse). Stop one before starting the other. `scripts/cleanup.sh` removes both workflows'
containers and networks, so it is the simplest way to switch.

### 17.8 Common mistakes

- Forgetting `cp .env.example .env`, or editing `.env.example` instead of `.env`.
- Running `docker compose up -d` after code changes without `--build` and wondering why nothing
  changed.
- Running `docker compose down -v` out of habit and losing the data.
- Using `docker compose down` from a different directory without the same project name → with
  `name: flask-mysql-app` pinned this is avoided.
- Exposing 3306 by adding a `ports:` block to the MySQL service.
- Editing `.env` passwords after the first start and expecting the existing volume to follow.

---

## 18. Application Testing

### 18.1 What I expect each endpoint to do

| Request | Expected result | Database involved |
|---|---|---|
| `GET /health` | `200`, body `{"status":"ok"}` | No |
| `GET /` | `200`, HTML page showing the form, the stored messages and the container hostname in the footer | Yes: creates `messages` if needed, then `SELECT` |
| `POST /submit` with `new_message=<text>` | `200`, JSON `{"message":"<text>"}` | Yes: `INSERT` |

### 18.2 Endpoint tests with curl

From the EC2 instance (or locally with Docker Desktop):

```bash
# Health: does not prove MySQL works, only that Gunicorn serves HTTP
curl -i http://localhost:5000/health
# HTTP/1.1 200 OK ... Content-Type: application/json ... {"status":"ok"}

# Home page: proves the full path through DNS and MySQL
curl -s -o /dev/null -w 'GET / -> %{http_code}\n' http://localhost:5000/
# GET / -> 200

# Submit a message
curl -i -X POST -d 'new_message=hello from curl' http://localhost:5000/submit
# HTTP/1.1 200 OK ... {"message":"hello from curl"}

# The message is now rendered from the database
curl -s http://localhost:5000/ | grep -o 'hello from curl' | head -n 1
# hello from curl
```

From my laptop against EC2, replace `localhost` with `<EC2_PUBLIC_IP>`:

```bash
curl -s http://<EC2_PUBLIC_IP>:5000/health
curl -s -o /dev/null -w '%{http_code}\n' http://<EC2_PUBLIC_IP>:5000/
```

If the laptop request times out while the instance request works, the problem is the security
group or routing, not the container (section 9.2).

### 18.3 Browser test

1. Open `http://<EC2_PUBLIC_IP>:5000/` (or `http://localhost:5000/` locally).
2. The page loads with the dark card, an empty message list (or previous messages) and the
   footer showing "Served by `<container hostname>`" — proof that the HTML came from the container
   and not from a cached file.
3. Type a message, click submit: the page does **not** reload; the message is appended by
   JavaScript (the browser console shows `POST /submit` returning `{"message": "..."}`).
4. Reload the page: the message is still displayed — it is now being read from MySQL.
5. Scroll the list, submit a second message, reload again: both are present.

### 18.4 Verify in MySQL

```bash
docker compose exec mysql sh -c 'mysql -u "$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE" -e "SELECT id, message FROM messages ORDER BY id DESC LIMIT 5;"'
```

Expected: rows whose `message` values match what was submitted, newest first. Manual workflow:

```bash
docker exec mysql-db mysql -u root -p"$MYSQL_ROOT_PASSWORD" -e "SELECT id, message FROM messages ORDER BY id DESC LIMIT 5;" appdb
```

### 18.5 Persistence, isolation and configuration tests

```bash
# 1. Data survives container removal: stop without -v, start again, message is still there
docker compose down
docker compose up -d
docker compose ps                        # wait for both healthy
curl -s http://localhost:5000/ | grep -c 'hello from curl'     # 1

# 2. MySQL is not published on the host
sudo ss -lntp | grep ':3306' || echo "3306 not published (expected)"
docker compose ps                        # PORTS column: only the flask service maps a port

# 3. Flask resolves MySQL by name on the project network
docker compose exec flask python -c "import socket; print(socket.gethostbyname('mysql'))"

# 4. Config comes from .env, not from the image
docker compose config                    # shows the substituted values (contains secrets)
docker inspect "$(docker compose ps -q flask)" --format '{{range .Config.Env}}{{println .}}{{end}}' | grep '^MYSQL_'

# 5. The image never contains the .env file
docker run --rm flask-mysql-app:1.0.0 sh -c 'ls -la /app; ls -la /app/.env 2>&1 || true'
#    /app lists app.py and templates only; "No such file or directory" for .env

# 6. Optional destructive test: down -v wipes the database (do this only on a lab database)
# docker compose down -v && docker compose up -d && curl -s http://localhost:5000/ | grep -c 'hello from curl'   # 0
```

### 18.6 Manual verification checklist

Use this checklist when you deploy. On my own EC2 instance I installed Docker, deployed the stack
with Docker Compose and confirmed the core data path — a message submitted through the app appears
in the `SELECT ... FROM messages` query — but I have not recorded terminal output or screenshots
for the other items yet, so I am leaving the boxes unticked rather than claiming checks I cannot
show. Copy the block into an issue or notes and tick each line as you verify it.

- [ ] `lsb_release -a` shows Ubuntu 22.04 or 24.04; `uname -m` is `x86_64` or `aarch64`
- [ ] Security group: 22 from my IP, 5000 from my IP, **no 3306 rule**
- [ ] `sudo bash scripts/install-docker.sh` completes; `docker --version` and `docker compose version` work
- [ ] `docker info` works as `ubuntu` without `sudo` after re-login
- [ ] `docker run --rm hello-world` succeeds
- [ ] `.env` exists with real values, is not world-readable (`ls -l .env`), and is **not** tracked by Git
- [ ] `docker compose config` succeeds with no warnings
- [ ] `bash scripts/build-image.sh` builds `flask-mysql-app:1.0.0`
- [ ] `docker run --rm flask-mysql-app:1.0.0 python -c "import app; print('ok')"` prints `ok`
- [ ] `docker compose up -d --build` finishes; `docker compose ps` shows both services `healthy`
- [ ] `curl -s http://127.0.0.1:5000/health` returns `{"status":"ok"}`
- [ ] `http://<EC2_PUBLIC_IP>:5000/` loads in the browser with the footer hostname
- [ ] Submitting a message appends it without reload; reloading keeps it
- [ ] `SELECT ... FROM messages` in the MySQL CLI shows the submitted rows
- [ ] `docker compose logs flask --tail=20` shows the access log for `POST /submit`
- [ ] `sudo ss -lntp` shows 5000 and **not** 3306
- [ ] `docker compose down` then `docker compose up -d`: the message is still present
- [ ] `docker compose down -v` then `docker compose up -d`: the message is gone (destructive, lab only)
- [ ] Manual workflow works after `docker compose down`: `bash scripts/run-container.sh` (optional)
- [ ] `bash scripts/cleanup.sh` leaves no `flask-app`, `mysql-db` or Compose containers behind
- [ ] Instance stopped or terminated after practice; no unattached Elastic IP

### 18.7 What I actually verified

I did these static and local checks on my Windows laptop without Docker:

| Check | How | Result |
|---|---|---|
| Shell syntax of all four scripts | `bash -n scripts/*.sh` using Git Bash | Pass (exit code 0 for all four) |
| ShellCheck on all four scripts | `shellcheck --shell=bash --severity=style scripts/*.sh` (ShellCheck 0.10.0) | 0 findings (exit code 0) |
| Dockerfile lint | `hadolint Dockerfile` (hadolint 2.12.0) | 0 findings (exit code 0) |
| Script argument handling and fail-clearly path | `bash scripts/cleanup.sh --help`, `--bogus`, and running the three Docker-dependent scripts with no Docker installed | Help text prints; unknown option exits 1; each script prints `[fail] docker is not installed...` and exits 1 instead of half-running |
| `.env` parser in `run-container.sh` | Extracted `load_env` and ran it on a sample file with CRLF endings, a comment, double quotes, single quotes and `=` inside a password | All values loaded correctly (pass) |
| Pinned dependencies install | Fresh Python 3.14.6 venv, `pip install -r requirements.txt` | Installed Flask 3.1.3, gunicorn 26.2.0, PyMySQL 1.2.3, cryptography 50.0.2 |
| Flask routes and template | Flask test client against the real `app.py`, with `get_conn` replaced by a fake connection and `MYSQL_*` set as Compose sets them | `/health` 200 `{"status":"ok"}` with no DB access; `GET /` 200 HTML containing the template title and both fake rows, `CREATE TABLE IF NOT EXISTS messages` ran once; `POST /submit` 200 `{"message": ...}` with a parameterised `INSERT`; connections closed; no repeated `CREATE` on the second request |
| `docker-compose.yml` | Parsed with PyYAML, asserted key properties, validated against the official Compose Specification JSON schema | 0 schema errors; no `version:`; MySQL has no `ports:`; `flask.depends_on.mysql.condition: service_healthy`; `MYSQL_HOST: mysql`; only Flask publishes a port |
| Cross-file consistency | Script comparing Compose interpolation variables with `.env.example`, app env vars with the Flask service, Dockerfile `COPY` sources with files on disk, `.dockerignore` against required files, `.gitignore` against `.env` | Pass |
| Line endings and encoding | Byte scan of all project files | All LF, no BOM, no CRLF |
| Gunicorn command (`app:app`) | `gunicorn --check-config app:app` | **Not runnable on my Windows laptop:** gunicorn requires POSIX (`fcntl`) and cannot even be imported on Windows. The check belongs inside the Linux container; my deployment later confirmed the container starts and serves the app through it |

The local checks above could not prove the stack would work, because they need Docker or AWS:
`docker build`, the container's Gunicorn health check, `docker compose up`, MySQL initialisation,
volumes, networking on a real Docker daemon, and the EC2 steps. **After writing this I installed
Docker on my EC2 instance, deployed the stack there with Docker Compose and verified the result in
SQL: a message submitted through the app was stored in the `messages` table and read back in the
MySQL CLI.** That confirms the full browser -> Gunicorn -> Flask -> MySQL path works on EC2. I
have not yet captured terminal output or screenshots for the individual checklist items above.

---

## 19. Troubleshooting

The full guide is in [`TROUBLESHOOTING.md`](TROUBLESHOOTING.md): a summary table with all 14
issues, detailed sections with real error messages, and a debugging toolkit. The quick version:

```bash
docker compose ps                 # what is running / exited / restarting / healthy / unhealthy
docker compose logs --tail=80    # the last lines of each service usually name the cause
docker compose config            # what Compose actually resolved from .env (contains secrets)
```

The 14 scenarios covered:

1. [Docker daemon not running](TROUBLESHOOTING.md#issue-1-docker-daemon-not-running)
2. [Permission denied](TROUBLESHOOTING.md#issue-2-permission-denied)
3. [Docker image build failure](TROUBLESHOOTING.md#issue-3-docker-image-build-failure)
4. [Port already allocated](TROUBLESHOOTING.md#issue-4-port-already-allocated)
5. [Container exits immediately](TROUBLESHOOTING.md#issue-5-container-exits-immediately)
6. [Flask unable to connect to MySQL](TROUBLESHOOTING.md#issue-6-flask-cannot-connect-to-mysql)
7. [MySQL authentication failure](TROUBLESHOOTING.md#issue-7-mysql-authentication-failure)
8. [Database not initialized](TROUBLESHOOTING.md#issue-8-database-not-initialized)
9. [Docker network problems](TROUBLESHOOTING.md#issue-9-docker-network-problems)
10. [Missing environment variables](TROUBLESHOOTING.md#issue-10-missing-environment-variables)
11. [DockerHub push failure](TROUBLESHOOTING.md#issue-11-dockerhub-push-failure)
12. [Containers repeatedly restarting](TROUBLESHOOTING.md#issue-12-containers-repeatedly-restarting)
13. [MySQL data disappearing](TROUBLESHOOTING.md#issue-13-mysql-data-disappearing)
14. [Gunicorn application startup failure](TROUBLESHOOTING.md#issue-14-gunicorn-application-startup-failure)

Command cheat sheet: [`docs/docker-commands.md`](docs/docker-commands.md).

---

## 20. Cleanup

### 20.1 Compose cleanup

```bash
# Stop and remove containers + network. The MySQL volume and the image are KEPT.
docker compose down

# Also remove the MySQL volume. DESTRUCTIVE: deletes all messages.
docker compose down -v

# Also remove the images used by the services, including mysql:8.0 (volumes kept)
docker compose down --rmi all

# Only the Flask image (our compose service has a custom image: name, so --rmi local would skip it)
docker image rm flask-mysql-app:1.0.0
```

### 20.2 `scripts/cleanup.sh`

I wrote one script that cleans up after **either** workflow and never touches anything outside
this project. It does **not** run `docker system prune`.

```bash
bash scripts/cleanup.sh                        # safe: removes containers + networks, keeps volumes and image
bash scripts/cleanup.sh --volumes              # DESTRUCTIVE: also deletes the MySQL data (asks for confirmation)
bash scripts/cleanup.sh --images               # also removes the built application image
bash scripts/cleanup.sh --volumes --images --yes   # no prompt (for scripts / when I am sure)
```

| What | Default | `--volumes` | `--images` |
|---|---|---|---|
| Standalone containers `flask-app`, `mysql-db` | removed | removed | removed |
| Standalone network `flask-net` | removed (if unused) | removed | removed |
| Compose stack (`docker compose down`, plus `-v` with `--volumes`) | removed | removed | removed |
| Standalone volume `flask-mysql-data` | **kept** | **deleted** | **kept** |
| Compose volume `flask-mysql-app_mysql_data` | **kept** | **deleted** (via `down -v`) | **kept** |
| Image `${IMAGE_NAME}:${IMAGE_TAG}` | **kept** | **kept** | **deleted** |

`--volumes` and `--images` prompt for confirmation unless `--yes` is passed. If `.env` is missing
the script still works: it falls back to the default names and passes harmless placeholder values
to `docker compose down` so the Compose stack can be removed.

### 20.3 Manual removal (what the script automates)

```bash
docker rm -f flask-app mysql-db
docker network rm flask-net
docker volume rm flask-mysql-data        # DESTRUCTIVE: deletes the manual workflow's database
docker image rm flask-mysql-app:1.0.0    # fails if a container still uses the image
```

Check nothing is left:

```bash
docker ps -a --filter name=flask-app --filter name=mysql-db --filter name=flask-mysql-app
docker network ls | grep -E 'flask-net|flask-mysql-app'
docker volume ls | grep -E 'flask-mysql-data|flask-mysql-app'
docker images | grep flask-mysql-app
```

### 20.4 EC2 teardown

- **Stop** the instance to pause billing for compute; the EBS root volume (and the Docker MySQL
  volume on it) is kept and billed at the small EBS rate.
- **Terminate** the instance when finished; deleting the root EBS volume destroys the database
  volume too. Take a `mysqldump` first if anything in it matters (section 15.7).
- Delete the security group only if no other instance uses it, and release any Elastic IP that is
  not associated with an instance.
- Nothing in this repository creates or deletes AWS resources.

### 20.5 Publishing to GitHub

This folder is published as `01-docker/` in the public repository
<https://github.com/NekoChongus/devops-portfolio>. That repository is the umbrella for all five
projects, each in its own numbered folder; Project 02 lives in
[`02-k8s-2node-ec2-lab/`](../02-k8s-2node-ec2-lab/README.md), and later stages are added as
`03-...` and so on next to `01-docker/`.

The commands used, run from `devops-portfolio/`:

```bash
git init -b main
git add 01-docker
git status                       # confirm .env is NOT listed; only .env.example should be staged
git commit -m "01-docker: Flask + MySQL with Docker, Compose and troubleshooting docs"
gh repo create NekoChongus/devops-portfolio --public --source=. --remote=origin --push
```

Before pushing, `git status --ignored` confirmed `.env` was never committed (the folder published
here had no `.env`), and the staged files were checked for secrets. Only `.env.example` with
placeholder values is tracked.

---

## 21. What I Learned

- **Images and containers are different things.** Building the image once and running it many
  times is what makes the deployment repeatable. Debugging "the container" usually means
  inspecting the container's state, logs and health — not editing the image by hand.
- **Layer order is a performance decision.** Copying `requirements.txt` and installing before
  copying `app.py` means code edits do not reinstall packages. Reading the build output showed me
  which layers were cached and which were rebuilt.
- **`EXPOSE` is documentation; publishing is a runtime choice.** Only `-p` or Compose `ports:`
  lets traffic in, which is how MySQL stays internal while Flask is public.
- **`localhost` is a trap with multiple containers.** Each container has its own loopback. The
  fix was understanding Docker's embedded DNS on user-defined bridges: Compose resolves service
  names (`mysql`), the manual workflow resolves container names (`mysql-db`). The default
  `bridge` network has no such DNS — that detail explains several "connection refused" errors at
  once.
- **Volumes are a lifecycle, not a toggle.** `docker rm` keeps data, `docker compose down` keeps
  data, `docker compose down -v` deletes it, and an EC2 termination deletes the disk the volume
  lives on. I now treat `-v` with the same caution as `rm -rf`.
- **MySQL's environment variables are first-boot only.** The database, user and password are
  created the first time the data directory is initialised. After that, `.env` is just what the
  app sends. This one rule explains both "access denied" and "unknown database" after changing
  `.env` on an existing volume.
- **"Running" is not "ready".** MySQL needs time to initialise before it accepts connections.
  Health checks plus `depends_on: condition: service_healthy` (and a wait loop in the manual
  script) express that dependency instead of hoping for the best with `sleep`.
- **Health endpoints have a purpose beyond Docker.** Keeping `/health` free of database calls
  means a database hiccup does not mark every web instance unhealthy. It also tells me something
  during debugging: healthy container + 500 page = problem between Flask and MySQL, not in
  Gunicorn.
- **Least privilege inside the container is cheap to do.** A dedicated `appuser`, a non-root
  MySQL user that only owns one database, and no published database port cost nothing and remove
  whole classes of problems.
- **Secrets hygiene is a set of small habits:** `.env` ignored by Git, excluded by
  `.dockerignore`, placeholders in `.env.example`, `${VAR:?}` guards in Compose, no `source .env`
  in scripts, no passwords in CLI arguments, and the `docker` group treated as root-equivalent.
- **Compose is executable documentation.** Reading `docker-compose.yml` tells me the whole
  topology — including "MySQL has no ports" — without running anything. The `version:` key is
  obsolete; `${VAR:?}` and `$$` escaping were the two syntax details that mattered.
- **Designing for the next stage changes small decisions now.** The app only reads environment
  variables, the image is one Gunicorn process on port 5000, and the database hostname is a
  variable — so the same image will work in Kubernetes with a `Service` named `mysql` later.
- **Honesty about what is tested.** Static checks caught typos (an `.env` loader tested with
  quotes and CRLF, a Compose file validated against the Compose Specification schema) but they
  could not prove the stack worked; only running it on a real Docker daemon did. The deployment
  then confirmed the whole path end to end when the message I submitted through the app showed up
  in the `messages` table. Recording the raw terminal output and screenshots is still a separate,
  worthwhile step.

---

## 22. Future Improvements

These are deliberately **not** implemented here; they belong to later stages or to a second pass
over this project.

1. **Capture deployment evidence** — save the terminal output for `docker build`,
   `docker compose up`, `docker compose ps` and `docker compose logs flask`, a browser screenshot,
   and the `SELECT ... FROM messages` result, then tick off the checklist in section 18.6. The
   deployment itself is done; what is missing is the recorded proof.
2. **Record Gunicorn and health-check output inside the Linux image** — `gunicorn --check-config
   app:app`, `docker inspect` health status, and the `/health` response. None of these can run on
   my Windows laptop; they belong in a short log captured from the running Linux container.
3. **Publish the image to Docker Hub** with a version tag, then reference the immutable tag (or
   digest) here, and try pulling it on a second machine with `docker compose pull`.
4. **CI with GitHub Actions** — on every push: `bash -n`/shellcheck for the scripts, YAML and
   Compose validation, `docker build` with build cache, a smoke test that starts the container and
   curls `/health`, and on a `v*` tag push the image to Docker Hub.
5. **CD to the EC2 host** — after CI passes, deploy the new tag from the pipeline (self-hosted
   runner or SSH step), or move directly to the EKS stage later.
6. **HTTPS with a domain** — put Caddy or Nginx in front of Flask with Let's Encrypt
   certificates, then publish only ports 80/443 and close host port 5000.
7. **Move the database out of a container** — point `MYSQL_HOST` at an RDS instance to prove the
   app's portability; automate backups and test a restore.
8. **Backups and monitoring** — scheduled `mysqldump` to S3, uptime checks against `/health`, and
   CloudWatch alarms for the instance.
9. **Application hardening** — server-side validation for `/submit` (empty/oversized messages),
   message timestamps and pagination, and a rate limit.
10. **Image hardening** — multi-stage build or smaller base, pin base images by digest, build for
    `linux/amd64` and `linux/arm64`, and scan with Trivy in CI.
11. **Run this app on Project 02, then EKS, Helm and CI/CD** — deploy the Flask + MySQL stack
    (instead of the nginx test workload) on the kubeadm cluster from Project 02, then carry it
    through Projects 03-05 reusing the image tagging convention and environment-variable contract.

