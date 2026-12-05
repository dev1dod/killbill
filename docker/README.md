# Kill Bill Docker image

The `docker-image` GitHub Actions workflow (`.github/workflows/docker-image.yml`) builds the
Kill Bill server (`profiles/killbill`) from this repository and pushes it to GitHub Container
Registry.

| Image | Contents |
|---|---|
| `ghcr.io/<owner>/killbill` | Tomcat 11 on Java 21 running the Kill Bill WAR |
| `ghcr.io/<owner>/killbill-db` | MariaDB 10.11 with the Kill Bill and Kaui schemas preloaded. For development and CI only. |

## When the workflow runs

| Event | Result |
|---|---|
| Push to `master` | Builds, tests, and pushes `:master` and `:sha-<short>` |
| Tag `killbill-X.Y.Z` | Builds, tests, and pushes `:X.Y.Z` and `:latest` |
| Pull request | Builds and tests only. Nothing is pushed. |
| Manual run (Actions tab) | Same as a push for the selected branch |

Each run starts the image against the `killbill-db` image and waits for
`/1.0/healthcheck` to answer before pushing anything.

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

## Running locally

```
KILLBILL_IMAGE=ghcr.io/<owner>/killbill:master \
KILLBILL_DB_IMAGE=ghcr.io/<owner>/killbill-db:master \
docker compose -f docker/docker-compose.yml up
```

- Kill Bill API: http://localhost:8080 (API explorer at `/api.html`)
- Kaui: http://localhost:9090

New packages on ghcr.io are private. Run `docker login ghcr.io` first, or make the package
public from its settings page.

## Before using in production

- Use a managed database instead of `killbill-db`, and set your own credentials.
- Run at least two instances behind a load balancer and a reverse proxy.
- Keep servers and the database on UTC.
- Encrypt sensitive properties with Jasypt.
- See https://docs.killbill.io/latest/userguide_deployment.html.
