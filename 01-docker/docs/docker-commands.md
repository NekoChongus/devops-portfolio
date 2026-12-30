# Docker command cheat sheet

Every command I use in this project, grouped by task, with a one-line note on what it does and
when I reach for it. Commands are written for the Docker Compose V2 CLI (`docker compose ...`,
with a space), which is what the `docker-compose-plugin` installs.

## Project quick reference

| Thing | Compose workflow | Manual workflow |
|---|---|---|
| Project / stack name | `flask-mysql-app` | — |
| Flask container | `flask-mysql-app-flask-1` (use `docker compose exec flask ...`) | `flask-app` |
| MySQL container | `flask-mysql-app-mysql-1` (use `docker compose exec mysql ...`) | `mysql-db` |
| Flask image | `flask-mysql-app:1.0.0` (from `.env`: `IMAGE_NAME` / `IMAGE_TAG`) | same image |
| MySQL image | `mysql:8.0` | `mysql:8.0` |
| Network | `flask-mysql-app_app-network` | `flask-net` |
| MySQL volume | `flask-mysql-app_mysql_data` | `flask-mysql-data` |
| Host port | `${APP_PORT:-5000}` -> container 5000 | `${APP_PORT}` -> container 5000 |
| DB hostname seen by Flask | `mysql` (service name) | `mysql-db` (container name) |

Run **one** workflow at a time; both publish the same host port.

---

## 1. Checking the installation

```bash
docker --version                   # client version
docker compose version             # Compose V2 plugin present
docker info                        # daemon reachable? storage driver, cgroup, running containers
docker version                     # client + server details
sudo systemctl status docker       # is the daemon running?
sudo journalctl -u docker -n 50 --no-pager   # why did it fail to start?
docker run --rm hello-world        # pull + run + remove: end-to-end smoke test
```

## 2. Images

```bash
# Build from ./Dockerfile with the project root as build context
docker build -t flask-mysql-app:1.0.0 .
docker build --progress=plain -t flask-mysql-app:1.0.0 .   # full, non-collapsed build output (debugging)

# Or via the project script (resolves paths from the script location)
bash scripts/build-image.sh
IMAGE_NAME=myuser/flask-mysql-app IMAGE_TAG=1.0.1 bash scripts/build-image.sh

# List and inspect
docker images                                        # all local images
docker images flask-mysql-app                         # filter by repository
docker image inspect flask-mysql-app:1.0.0 --format '{{.Size}} {{.Created}} {{json .Config.Cmd}}'
docker history flask-mysql-app:1.0.0                  # layers, sizes - shows why copying requirements first matters

# Tagging: name[:tag]. No registry = Docker Hub. Without a tag, "latest" is implied - we avoid that.
docker tag flask-mysql-app:1.0.0 myuser/flask-mysql-app:1.0.0

# Pull / remove
docker pull mysql:8.0
docker image rm flask-mysql-app:1.0.0                 # fails if a container still uses it
docker image rm -f flask-mysql-app:1.0.0              # force (only for this project's image)
```

## 3. Containers

```bash
# Run a container (manual workflow builds the same flags; see scripts/run-container.sh)
docker run -d --name flask-app -p 5000:5000 flask-mysql-app:1.0.0
docker run --rm -it flask-mysql-app:1.0.0 sh          # throwaway interactive shell, removed on exit
docker run --rm flask-mysql-app:1.0.0 gunicorn --check-config app:app   # validate Gunicorn config

# List
docker ps                                             # running containers
docker ps -a                                          # including stopped ones
docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'
docker ps -a --filter "name=flask-app" --filter "name=mysql-db"

# Logs (stdout/stderr of PID 1 - here Gunicorn and mysqld)
docker logs flask-app
docker logs -f --tail=50 flask-app                    # follow last 50 lines, Ctrl+C to stop following
docker logs --since 10m flask-app 2>&1 | grep -i error

# Lifecycle
docker stop flask-app                                 # SIGTERM, then SIGKILL after timeout
docker start flask-app
docker restart flask-app
docker rm flask-app                                   # only when stopped
docker rm -f flask-app                                # force remove, even if running

# Inspect state, exit code, health, environment, mounts
docker inspect flask-app --format '{{.State.Status}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}} restarts={{.RestartCount}}'
docker inspect flask-app --format '{{json .State.Health}}'          # last health check output
docker inspect flask-app --format '{{range .Config.Env}}{{println .}}{{end}}' | grep '^MYSQL_'
docker inspect flask-app --format '{{json .Mounts}}'
docker inspect flask-app --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}'
docker port flask-app                                                # published ports

# Processes and resources
docker top flask-app
docker stats --no-stream
timeout 5 docker events --since 30m --filter container=flask-app | tail -n 30   # recent start/die/health events
```

### `docker exec`: running a command inside a running container

```bash
docker exec -it flask-app sh                           # shell inside the Flask container
docker exec -it mysql-db mysql -u root -p              # interactive MySQL CLI (prompts for root password)
docker exec mysql-db mysql -u root -p"$MYSQL_ROOT_PASSWORD" -e "SHOW DATABASES;"   # non-interactive
docker exec -it flask-app python -c "import socket; print(socket.gethostbyname('mysql-db'))"
docker exec flask-app env | sort | grep MYSQL
```

`exec` starts an extra process in the existing container's namespaces: same filesystem, network
and environment. It only works while the container is running. Use `docker compose run --rm`
(respectively `docker run --rm`) to get a shell in a new container when the old one is stopped or
misconfigured.

## 4. Ports and networking

```bash
# Create a user-defined bridge network (embedded DNS works on these; default bridge has none)
docker network create --driver bridge flask-net

docker network ls
docker network inspect flask-net
docker network inspect flask-net --format '{{range .Containers}}{{.Name}} {{end}}'

# Attach / detach a running container
docker network connect flask-net mysql-db
docker network disconnect flask-net mysql-db

docker network rm flask-net                            # fails while containers are attached

# DNS check from inside a container
docker exec flask-app python -c "import socket; print(socket.gethostbyname('mysql-db'))"
docker compose exec flask python -c "import socket; print(socket.gethostbyname('mysql'))"
docker compose exec flask python -c "import socket; s=socket.create_connection(('mysql',3306),3); print('reachable'); s.close()"

# Who is listening on the host?
sudo ss -lntp | grep -E ':(5000|3306)\b'
```

## 5. Volumes

```bash
docker volume create flask-mysql-data
docker volume ls
docker volume inspect flask-mysql-data                 # shows Mountpoint on the host
docker volume rm flask-mysql-data                      # DESTRUCTIVE: deletes the database files
docker volume prune                                    # DESTRUCTIVE: removes ALL unused volumes on the host - avoid

# Is the data really inside the volume? (read-only peek from a temporary container)
docker run --rm -v flask-mysql-data:/data:ro debian:bookworm-slim ls -la /data | head -n 20
```

A named volume is deleted only by `docker volume rm`, `docker volume prune`, `docker compose down -v`
or `bash scripts/cleanup.sh --volumes`. `docker rm` on a container does not delete its volumes.

## 6. MySQL inside its container

```bash
# Compose workflow (project root)
docker compose exec mysql mysql -u root -p
docker compose exec mysql mysqladmin ping -h 127.0.0.1 -u root -p
docker compose exec mysql sh -c 'mysql -u "$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE" -e "SHOW TABLES; DESCRIBE messages; SELECT * FROM messages ORDER BY id DESC LIMIT 10;"'
docker compose exec mysql sh -c 'mysql -u "$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE" -e "SELECT COUNT(*) AS messages FROM messages;"'

# Manual workflow
docker exec -it mysql-db mysql -u root -p
docker exec mysql-db mysql -u root -p"$MYSQL_ROOT_PASSWORD" -e "SHOW DATABASES;"
docker exec mysql-db mysql -u root -p"$MYSQL_ROOT_PASSWORD" -e "SELECT user, host, plugin FROM mysql.user;"

# Backups (run from the host; the dump is written to a host file)
docker compose exec -T mysql sh -c 'exec mysqldump -u root -p"$MYSQL_ROOT_PASSWORD" "$MYSQL_DATABASE"' > backup.sql
docker compose exec -T mysql sh -c 'exec mysql -u root -p"$MYSQL_ROOT_PASSWORD" "$MYSQL_DATABASE"' < backup.sql
```

Inside the `mysql>` prompt:

```sql
SHOW DATABASES;
USE appdb;
SHOW TABLES;
DESCRIBE messages;
SELECT * FROM messages ORDER BY id DESC;
SELECT user, host FROM mysql.user;
```

The `messages` table is created by `app.py` on the first request to `/` or `/submit`, not by
MySQL's initialisation scripts, so `SHOW TABLES` is empty on a brand-new database until the app
has served one page.

## 7. Docker Hub

```bash
docker login -u <dockerhub-username>                  # prompts for a personal access token
docker info | grep -i username                        # who am I logged in as?

docker tag flask-mysql-app:1.0.0 <dockerhub-username>/flask-mysql-app:1.0.0
# or rebuild directly under the Hub name:
IMAGE_NAME=<dockerhub-username>/flask-mysql-app IMAGE_TAG=1.0.0 bash scripts/build-image.sh

docker push <dockerhub-username>/flask-mysql-app:1.0.0
docker pull <dockerhub-username>/flask-mysql-app:1.0.0

docker logout                                          # drop stored credentials from ~/.docker/config.json
```

Never write the token or password into `.env`, scripts or the repository. For a private
repository the second machine must `docker login` first; public repositories can be pulled
without login.

Running the pulled image on another machine:

```bash
docker pull <dockerhub-username>/flask-mysql-app:1.0.0
docker run -d --name flask-app -p 5000:5000 \
  -e MYSQL_HOST=<mysql-host> -e MYSQL_PORT=3306 \
  -e MYSQL_USER=appuser -e MYSQL_PASSWORD=<password> -e MYSQL_DB=appdb \
  <dockerhub-username>/flask-mysql-app:1.0.0
```

Or, with the project files present, set `IMAGE_NAME=<dockerhub-username>/flask-mysql-app` and
`IMAGE_TAG=1.0.0` in `.env`, then `docker compose pull && docker compose up -d --no-build`.

## 8. Docker Compose (V2)

All of these run from the project root, where `docker-compose.yml` and `.env` live.

```bash
# Validate / inspect the final configuration (substitutes .env - contains secrets)
docker compose config
docker compose config --services
docker compose config --volumes

# Build and start
docker compose up -d --build                           # build changed images, then start detached
docker compose up -d                                   # start detached, build only if image missing
docker compose pull                                    # pull images that have "image:" set
docker compose up -d --no-build                        # never build, use the local/pulled image

# Day-to-day
docker compose ps                                     # status + health (running services)
docker compose ps -a                                  # including stopped
docker compose logs --tail=80
docker compose logs -f flask                          # follow the web tier
docker compose logs -f mysql
docker compose exec flask sh
docker compose exec mysql mysql -u root -p
docker compose restart flask                          # restarts the container; keeps its existing env vars
docker compose up -d                                  # recreate containers whose config/env changed in .env
docker compose top

# Rebuild after code changes (the running container keeps the old image until recreated)
docker compose up -d --build

# Stop
docker compose stop                                   # stop containers, keep them
docker compose down                                   # remove containers + network; volume and image KEPT
docker compose down -v                                # DESTRUCTIVE: also removes the MySQL volume (all messages lost)
docker compose down --rmi all                         # also remove the images used by the services (incl. mysql:8.0)
docker compose down --rmi local                       # only images without a custom "image:" name (not our flask image)
docker compose ls                                     # running Compose projects on this host
```

`docker compose down` keeps the named volume `flask-mysql-app_mysql_data` on purpose. Only
`-v` deletes it. The project scripts wrap the same commands:

```bash
bash scripts/install-docker.sh                        # install Docker Engine + Compose on Ubuntu
bash scripts/build-image.sh                           # docker build with configurable name/tag
bash scripts/run-container.sh                         # manual two-container workflow
bash scripts/cleanup.sh                               # safe cleanup: containers + network, keeps data/image
bash scripts/cleanup.sh --volumes                     # also deletes the MySQL data (asks first)
bash scripts/cleanup.sh --volumes --images --yes      # non-interactive, also removes the image
```

## 9. Disk usage and safe housekeeping

```bash
docker system df                                      # space used by images, containers, volumes, build cache
docker image prune                                    # dangling images only (untagged layers)
docker builder prune                                  # build cache only
# Do NOT use "docker system prune -a --volumes" on a shared host: it deletes every unused
# image, container, network AND volume, not just this project's.
```

## 10. One-liners for verifying this project

```bash
# Web tier health (no DB) and full path (touches MySQL)
curl -s http://localhost:5000/health
curl -s -o /dev/null -w 'GET / -> %{http_code}\n' http://localhost:5000/
curl -s -X POST -d 'new_message=hello from curl' http://localhost:5000/submit
curl -s http://localhost:5000/ | grep -c 'hello from curl'

# On EC2 replace localhost with the public IP
curl -s http://<EC2_PUBLIC_IP>:5000/health

# Confirm the database is not published on the host (expect no output)
sudo ss -lntp | grep ':3306'

# Confirm data survives a Compose down/up cycle (no -v)
docker compose down && docker compose up -d
curl -s http://localhost:5000/ | grep -c 'hello from curl'

# Confirm Flask resolves MySQL by name inside the network
docker compose exec flask python -c "import socket; print(socket.gethostbyname('mysql'))"
```
