# AGENTS.md

Pipeline application for the master thesis "Enhancing Software Supply Chain Security Through Verifiable Identity Chains
and Impersonation Prevention" (TU Berlin, submission 2027-02-22). This is a PoC, not production. The application only
exists to give the pipeline something to build, test, deliver and deploy, so keep it small. The thesis work is the
pipeline around it.

Thesis concept doc: https://claude.ai/artifact/8gPz6sHzu7X7pfbXykUAwY
Infrastructure: `../network`, with its own `AGENTS.md`

## Stack

Kotlin 2.3, Spring Boot 4.1 (Web MVC, Actuator), Java 25 toolchain, Gradle 9.9 wrapper, CycloneDX SBOM plugin. Packages
go to GitHub Packages (Maven) and images to the GitHub Container Registry, both under the `chain-of-trust-lab`
organization.

| Name           | Value                                                                              |
|----------------|------------------------------------------------------------------------------------|
| Artifact group | `com.github.chain-of-trust-lab`                                                    |
| Artifact name  | `rest-api`                                                                         |
| Version        | `0.0.1-<12-character commit SHA>`, read from Git, so builds need the `.git` folder |
| Kotlin package | `com.github.chainoftrustlab.restapi` (Kotlin package names have no hyphens)        |
| Health check   | `/actuator/health`, the only Actuator endpoint exposed                             |

## Current state

The application has one endpoint, `GET /greeting`, for the image smoke test, plus the health check.
`.github/workflows/pipeline.yml` ("Delivery Pipeline") runs six jobs in a chain: Build Package, Test Package, Deliver Package, Build
Image, Test Image and Deliver Image. Build Package is the first step: it compiles the commit, runs the unit tests and
packages the jar, and records the digest of the unit-test report. Each job runs on its stage's self-hosted runner (`build`, `test` or
`deliver`), so the jobs of a stage share one machine. The Gradle jobs run in a `gradle:9.9.1-jdk25` container pinned by
digest, with the runner's Gradle limits passed on the command line and the Gradle home inside the container. The test jobs only print a message,
and no job issues VCs yet.
`.github/workflows/agents.yml` ("Agent Check", run by hand) checks on each runner host that the job reaches its own
agent through `/etc/agent/url` and `/etc/agent/admin-api-key`, and that the agent has an active connection to the
project agent.
Deliver Package uploads the built jar to GitHub Packages with `curl`, so the published file is the built one. Build
Image downloads it from there, checks its digest and builds the image. Deliver Image pushes the saved image to
`ghcr.io/chain-of-trust-lab/rest-api` with `crane`, because the `deliver` runner has no Docker. A version can be
published only once, so re-running the workflow for the same commit fails at Deliver Package.
Clean builds of one commit give the same jar digest on one machine, including from an empty Gradle cache.
This has not been tested across machines or operating systems.

`README.md` stays short on purpose. Thesis details belong in the doc.

## Commands

```shell
./gradlew test       # also generates the SBOM
./gradlew bootJar    # build/libs/<name>-<version>.jar, with the SBOM at META-INF/sbom/application.cdx.json
./gradlew bootRun
```

Gradle needs a JDK on the host to start. It then compiles and tests with any Temurin 25, and the Foojay plugin downloads
one if none is installed. The exact version is not checked, so two builds on different JDK updates may differ.

The image is built from the jar delivered to the package registry, never from source. The pipeline downloads it, checks
its digest and saves it as `rest-api.jar` before running `docker build`.

After changing a dependency or plugin, update the pins and review what changed:

```shell
./gradlew dependencies --write-locks
./gradlew --write-verification-metadata sha256 dependencies test bootJar
```

Do not regenerate the pins to get past a verification failure without finding out why the checksum changed.

## Pipeline to implement

Workflows go in `.github/workflows`. Each step verifies, works, then attests. A step that issues a VC links it to the
previous VC by hash and to its artifact by digest.

| Stage (runner label) | Step                                   | Verifies first                               | Issues                                                                  |
|----------------------|----------------------------------------|----------------------------------------------|-------------------------------------------------------------------------|
| Outside the pipeline | Maintainer commits                     |                                              | Source committed                                                        |
| `build`              | Build package (compile, unit tests)    | Source committed                             | Package built: commit SHA, workflow digest, SBOM, unit-test report and package digests |
| `test`               | Test package (dependency scan)         | Package built, package digest                | Package tested                                                          |
| `deliver`            | Deliver package                        | Package built, Package tested                | Package published                                                       |
| `build`              | Build image from the delivered package | Package published, recomputed package digest | Image built                                                             |
| `test`               | Test image                             | Image built                                  | Image tested                                                            |
| `deliver`            | Deliver image                          | Image built, Image tested                    | Image published                                                         |
| `deploy`             | Approve and deploy                     | Full chain, revocation, policy               | Image approved (approvers), Image deployed (gate)                       |

The doc is the source of truth for VC contents, credential types and the attack scenarios A1-A12. If they disagree with
this table, follow the doc and fix the table.

## Rules

- Never print, log or commit agent API keys, wallet keys, seeds or tokens.
- Commit or push only when asked. `main` is the default branch. End commit messages with the attribution line your tool
  specifies, if any.
- Never trigger a workflow that uses the self-hosted runners with `pull_request` or `pull_request_target`. A fork's code
  would run on them.
- Attack scenarios use benign payloads only, in private repositories or clearly labeled test namespaces.
- Check pipeline changes against A1-A12, and keep the doc's system design and "PoC limitations" consistent with this
  repository.

## Things that are easy to break

- **Digests must be stable.** The design needs a reproducible build, so anything that changes the package between two
  builds of one commit breaks digest checks and the evaluation's false rejection rate. Compare the SHA-256 of two clean
  builds after changing the build. `build.gradle.kts` removes the SBOM's `serialNumber` and `timestamp` for this reason.
- **The version does not show uncommitted changes.** A build with local changes gets the same version as its commit, so
  only build published packages from a clean checkout.
- **The SBOM is not an exact list of the jar's libraries.** It covers `runtimeClasspath`, so it includes Spring Boot
  starters and `jackson-bom`, which the jar does not ship. The jar's `spring-boot-jarmode-tools` is not in the SBOM.
- **Build inputs are pinned, so changing them can change the digest.** The pins are `distributionSha256Sum`,
  `gradle.lockfile`, `gradle/verification-metadata.xml` and the build container's digest. Changing the lockfile can change
  `BOOT-INF/classpath.idx` even when the libraries stay the same.
- **Verification checksums are not signatures.** They were recorded on first download, so they detect later changes but
  do not prove the first download was genuine. `-sources` and `-javadoc` jars are trusted without checks so that IDEs
  can download them.
- **Keep the jar whole in the image.** The design relies on checking `/app/app.jar` against the Package published VC, so
  do not extract it into layers. Read the file without running the image, because a malicious image could fake the
  result. The hash does not cover other layers, the entrypoint or the environment.
- **Keep the base image pinned by digest.** The Image built VC records it, and the tag alone can move.
- **Keep Actuator limited to `health`.** Exposure and the disabled `/actuator` list are set in `application.yaml`, and
  `EndpointTests` covers them. Spring Boot has no built-in `status` endpoint: the status is in the health response.
- **Role credentials name this repository.** Their scope is `project:github.com/chain-of-trust-lab/rest-api`. Renaming
  or moving the repository means reissuing them from `../network/04.bootstrap`.
- **Run agent calls on the runner host, not in a `container:` job.** The agent's address and key are in
  `/etc/agent/url` and `/etc/agent/admin-api-key`, and these are not mounted in a container. They are not GitHub secrets.
- **Each runner reaches only its own agent, over the private IP.** `<agent>.agents.goyes.info` is blocked from a runner.
- **Docker exists only on `build` and `deploy`.** The `build` and `test` runners have Gradle limits: no daemon, 1 GB heap
  and one worker on a `t3.small`. The network project's setup scripts install no JDK, so a Gradle job must provide one.
- **Runners are long-lived.** One job can affect the next, so do not trust Gradle caches or files left in the workspace
  as evidence.

## Testing changes

- Run `./gradlew test` for application and build changes.
- No job calls an agent yet, so the runner-to-agent rules and the key file are unproven until the first one does.
- Say plainly what ran locally, what ran on a real runner, and what has not run at all.
