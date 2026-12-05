# Kill Bill Docker image

The `docker-image` GitHub Actions workflow (`.github/workflows/docker-image.yml`) builds a
Kill Bill **release** (`profiles/killbill`) and pushes it to GitHub Container Registry.

The Kill Bill code comes from the official release tag (`killbill-X.Y.Z`) in
`github.com/killbill/killbill`, not from this repository's `master`. This repository only
provides the pipeline: the workflow checks out the release tag and copies `docker/` into it.
By default it builds the latest release.

| Image | Contents |
|---|---|
| `ghcr.io/<owner>/killbill` | Tomcat 11 on Java 21 running the Kill Bill WAR |
| `ghcr.io/<owner>/killbill-db` | MariaDB 10.11 with the Kill Bill and Kaui schemas preloaded. For development and CI only. |

Tags: `:X.Y.Z` for the release, plus `:latest` when it is the newest release.

## When the workflow runs

| Event | Result |
|---|---|
| Daily schedule | If a new Kill Bill release is out and not published yet, builds, tests, and pushes it |
| Manual run (Actions tab > docker-image > Run workflow) | Builds, tests, and pushes the version you enter, or the latest release if empty. Skips a version that is already published unless you tick **force**. |
| Push to `master` | Rebuilds and pushes the latest release, because the pipeline changed |
| Pull request | Builds and tests the latest release. Nothing is pushed. |

Each run starts the image against the `killbill-db` image and waits for
`/1.0/healthcheck` to answer before pushing anything.

The Dockerfile targets Tomcat 11 and Jakarta EE, so it supports Kill Bill 0.25 and later.
Kill Bill 0.24 and earlier use `javax` and need Tomcat 9, so they will not start with it.

## Kill Bill libraries

Since Kill Bill 0.25.5, the parent POM `killbill-oss-parent` and the Kill Bill libraries it pins
(`killbill-api`, `killbill-plugin-api`, `killbill-commons`, `killbill-platform`,
`killbill-base-plugin`, `killbill-client-java`) are published only to Kill Bill's private
Cloudsmith repositories, not to Maven Central. Third-party libraries still come from Maven Central.
The workflow gets the Kill Bill libraries in one of two ways.

**Built from source (default, no credentials).** `docker/build-kb-deps.sh`:

1. reads the `killbill-oss-parent` version from `pom.xml`, and the library versions it pins;
2. skips any library that Maven Central already has;
3. clones each other library from `github.com/killbill` at its release tag, and checks the tag's
   commit against `docker/kb-deps.lock`, so a moved tag fails the build;
4. points each library's parent POM at the same `killbill-oss-parent` version, so every library
   compiles against the versions Kill Bill itself uses;
5. builds them in dependency order. `killbill-platform` is built in two passes around
   `killbill-base-plugin`, because the two depend on each other.

The result is stored in the GitHub Actions cache, keyed by the versions. The first run for a set
of versions takes much longer; later runs restore the cache in seconds.

When you sync this fork and the parent version changes, the script picks up the new versions
automatically. Add the new tags to `docker/kb-deps.lock`: the build log prints the lines to add.
The build fails if the parent pins a `-SNAPSHOT` version, because there is no tag to build.

Limitations: the libraries' own tests are skipped, and the result is not byte-for-byte identical
to Kill Bill's binaries. Plugins and Kaui are not built.

**From Cloudsmith (if you have access).** Add these repository secrets (Settings > Secrets and
variables > Actions) and the workflow downloads Kill Bill's binaries instead of building them:

- `CLOUDSMITH_CENTRAL_PASSWORD`
- `CLOUDSMITH_KILLBILL_MAVEN_REPO_PASSWORD`

To build the image yourself without Cloudsmith:

```
docker/build-kb-deps.sh build      # needs Java 21, Maven 3.10+, git, curl
docker build -f docker/Dockerfile --build-context kbdeps=./kb-deps -t killbill .
```

## Configuration

The image reads `/var/lib/killbill/killbill.properties`; the default is
`docker/killbill.properties`. Override settings in either of two ways:

- Mount your own file: `-v /path/killbill.properties:/var/lib/killbill/killbill.properties`
- Set environment variables: `KB_` plus the property name with dots replaced by underscores,
  for example `KB_org_killbill_dao_url=jdbc:mysql://mydb:3306/killbill`

Plugins are loaded from `/var/lib/killbill/bundles`. Mount a volume there to keep them.

## Production settings built into the image

These follow Kill Bill's deployment guide:

| Setting | Detail |
|---|---|
| UTC | `TZ=UTC` and `-Duser.timezone=UTC` |
| Entropy | `-Djava.security.egd=file:/dev/./urandom` |
| JVM memory | `-XX:MaxRAMPercentage=75.0`: the heap is 75% of the container's memory limit. Set a memory limit on the container (2 GB or more). Override with `JAVA_OPTS=-Xmx…`. |
| Behind a proxy | Tomcat's `RemoteIpValve` reads `X-Forwarded-For`, `X-Forwarded-Proto` and `X-Forwarded-Port` from proxies on private networks (10/8, 172.16/12, 192.168/16, 127/8). With SSL terminated at the load balancer, Location headers then use `https` and the public host. If your proxy uses public IPs, set `internalProxies` on the valve. |
| Access log | `logs/localhost_access_log.*.txt` records the path without query strings (`%m %U`), so card data passed as plugin properties is never logged. |
| Logger bundle | `killbill-platform-osgi-bundles-logger` is installed in `bundles/platform`, so OSGi and plugin logs go through Kill Bill's logging. |

If you mount a volume at `/var/lib/killbill/bundles`, a new named volume is filled with the
image's `platform/` folder, but an existing volume or a bind mount hides it. In that case, copy
the logger bundle into `<volume>/platform/` yourself, and update it when you upgrade Kill Bill.

## Running locally

```
KILLBILL_IMAGE=ghcr.io/<owner>/killbill:0.25.7 \
KILLBILL_DB_IMAGE=ghcr.io/<owner>/killbill-db:0.25.7 \
docker compose -f docker/docker-compose.yml up
```

- Kill Bill API: http://localhost:8080 (API explorer at `/api.html`)
- Kaui: http://localhost:9090

New packages on ghcr.io are private. Run `docker login ghcr.io` first, or make the package
public from its settings page.

## Before using in production

- Use a managed database instead of `killbill-db`, and set your own credentials.
- Replace the default `admin` / `password` user (`shiro.ini` in the WAR).
- Run at least two instances behind a load balancer and a reverse proxy. Use
  `/1.0/healthcheck` for the load balancer and don't expose Kill Bill directly.
- Keep servers and the database on UTC.
- Encrypt sensitive properties with Jasypt.
- Monitor `bus_events` (should be nearly empty), `notifications` rows that are `AVAILABLE`
  with an `effective_date` in the past, and payment transactions in `UNKNOWN` state.
- See https://docs.killbill.io/latest/userguide_deployment.html.
