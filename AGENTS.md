# AGENTS.md

Shared rules: read `../home/AGENTS.md` first.

This is the thesis pipeline application. The application exists only to give the pipeline something to build, test,
publish and deploy, so keep it small. The thesis work is the pipeline around it.

## Stack

The stack is Kotlin 2.3, Spring Boot 4.1 with Web MVC and Actuator, a Java 25 toolchain, the Gradle 9.9 wrapper and the
CycloneDX SBOM plugin. Packages go to GitHub Packages as Maven packages, and images go to the GitHub Container Registry.
Both are under the `chain-of-trust-lab` organization.

| Name           | Value                                                                              |
|----------------|------------------------------------------------------------------------------------|
| Artifact group | `com.github.chain-of-trust-lab`                                                    |
| Artifact name  | `rest-api`                                                                         |
| Version        | `0.0.1-<12-character commit SHA>`, read from Git, so builds need the `.git` folder |
| Kotlin package | `com.github.chainoftrustlab.restapi` (Kotlin package names have no hyphens)        |
| Health check   | `/actuator/health`, the only Actuator endpoint exposed                             |

## Current state

The application has one endpoint, `GET /greeting`, for the image smoke test, and the health check.

`.github/workflows/pipeline.yml`, named "Delivery Pipeline", runs the jobs in [Pipeline](#pipeline). Each job runs on
its stage's self-hosted runner, so the jobs of a stage share one machine. The test jobs are placeholders that write a
report with the result Passed.

`.github/provenance/provenance.sh` (bash, curl, jq) verifies each job's predecessor credential and issues its own; its
`usage` lists the commands. Beyond ACA-Py's proof check, it checks the signer, the type, `pipelineRun` including the
workflow digest from git, the artifact digest, the Chain of Authority and every link digest. The Chain of Authority is
the repository agent's Release Custodian credential from `ORGANIZATION_DID` and, for each issuer, both of its role
credentials: the organization's, which names no repository, and the repository agent's, with `scope` equal to the
repository URL. Each role credential must be signed by its issuer. `ORGANIZATION_DID` is a repository variable and the trust anchor;
the jobs fail if it is unset.

`.github/workflows/agents.yml`, "Agent Check", runs only by hand. It checks on each runner host that the job reaches its
own agent and that the agent has an active connection to the repository agent.

The image digest is the manifest digest that `crane digest --tarball` computes from the `docker save` tarball, with the
same pinned crane (`.github/actions/crane`) in Build Image, Test Image and Publish Image. Publish Image pushes the image
because the `publish` runner has no Docker, and checks that `crane push` and the registry give the same digest.

Clean builds of one commit give the same jar digest on one machine, including from an empty Gradle cache. Nobody has
tested this across machines or operating systems.

`README.md` stays short on purpose. Thesis details belong in the doc.

## Commands

```shell
./gradlew test       # also generates the SBOM
./gradlew bootJar    # build/libs/<name>-<version>.jar, with the SBOM at META-INF/sbom/application.cdx.json
./gradlew bootRun
```

Gradle needs a JDK on the host to start. It then compiles and tests with any Temurin 25, and the Foojay plugin
downloads one if none is installed. Gradle does not check the exact version, so two builds on different JDK updates may
differ.

The pipeline builds the image from the jar published to the package registry, never from source. It downloads the jar,
checks its digest and saves it as `rest-api.jar` before it runs `docker build`.

After you change a dependency or plugin, update the pins and review what changed:

```shell
./gradlew dependencies --write-locks
./gradlew --write-verification-metadata sha256 dependencies test bootJar
```

Do not regenerate the pins to get past a verification failure without finding out why the checksum changed.

## Pipeline

Each step verifies, then does its work, then attests. A step that issues a credential links it to the previous
credential by hash and to its artifact by digest. A stage receives only its predecessor's credential and the Chain of
Authority of that credential's issuer.

| Stage (runner label) | Job                                  | Verifies first                                  | Issues                                                        |
|----------------------|--------------------------------------|-------------------------------------------------|---------------------------------------------------------------|
| Outside the pipeline | `maintainer-attestor`                | The run builds the maintainer's commit          | Source committed                                              |
| `build`              | Verify Source                        | Source committed for this run and commit (waits up to 1 hour) |                                                 |
| `build`              | Build Package (container)            |                                                 |                                                               |
| `build`              | Attest Package                       | Source committed, jar and unit-test report digests | Package built: commit, SBOM, unit-test report and jar digests |
| `test`               | Test Package (placeholder)           | Package built, jar digest                       | Package tested                                                |
| `publish`            | Publish Package                      | Package tested, jar digest                      | Package published                                             |
| `build`              | Build Image                          | Package published, its location, jar digest     | Image built                                                   |
| `test`               | Test Image (placeholder)             | Image built, image digest                       | Image tested                                                  |
| `publish`            | Publish Image                        | Image tested, image digest                      | Image published                                               |
| Outside the pipeline | `gatekeeper-attestor`                | Image published                                 | Image approved                                                |
| `deploy`             | Deploy                               | Verifiable identity chain, once approved (waits up to 4 hours) | Image deployed (Production)                                   |

People issue the two credentials outside the pipeline: the Authorized Maintainer with
`github.com/chain-of-trust-lab/maintainer-attestor` from the maintainer agent, and the Gatekeeper with
`github.com/chain-of-trust-lab/gatekeeper-attestor` from the gatekeeper agent. A push to `main` starts a run, and
Verify Source waits for the Source committed credential. The maintainer then runs maintainer-attestor with the run id
and the pushed commit. Once Publish Image is done, the Gatekeeper runs gatekeeper-attestor with the same run id while
Deploy waits. Each attestor's README has its command.

These are not done yet:

- Revocation and policy checks at the Deploy stage.
- Real tests.
- A check of `/app/app.jar` in the image.

If the doc disagrees with this table, follow the doc and fix the table.

## Rules

- Never trigger a workflow that uses the self-hosted runners with `pull_request` or `pull_request_target`. A fork's code
  would run on them.
- Attack scenarios use benign payloads only, in private repositories or clearly labeled test namespaces.
- Pipeline changes update the doc's system design and "PoC limitations".

## Things that are easy to break

- **Digests must be stable.** The design needs a reproducible build. Anything that changes the package between two
  builds of one commit breaks the digest checks and the evaluation's false rejection rate. Compare the SHA-256 of two
  clean builds after you change the build. `build.gradle.kts` removes the SBOM's `serialNumber` and `timestamp` for
  this reason.
- **Every pipeline run needs a new commit.** A version can be published only once, so a re-run fails at Publish
  Package. A re-run is also a new run attempt, which needs a new Source committed credential.
- **The version does not show uncommitted changes.** A build with local changes gets the same version as its commit, so
  build published packages only from a clean checkout.
- **The SBOM is not an exact list of the jar's libraries.** It covers `runtimeClasspath`, so it includes Spring Boot
  starters and `jackson-bom`, which the jar does not ship. The jar's `spring-boot-jarmode-tools` is not in the SBOM.
- **Build inputs are pinned, so changing them can change the digest.** The pins are `distributionSha256Sum`,
  `gradle.lockfile`, `gradle/verification-metadata.xml` and the build container's digest. A change to the lockfile can
  change `BOOT-INF/classpath.idx` even when the libraries stay the same.
- **Verification checksums are not signatures.** Gradle recorded them on the first download, so they detect later
  changes but do not prove that the first download was genuine. Gradle trusts `-sources` and `-javadoc` jars without
  checks so that IDEs can download them.
- **Keep the jar whole in the image.** The design relies on checking `/app/app.jar` against the Package published
  credential, so do not extract the jar into layers. Read the file without running the image, because a malicious image
  could fake the result. The hash does not cover other layers, the entrypoint or the environment.
- **Keep the base image pinned by digest.** The Image built credential records the digest, and the tag alone can move.
- **Keep Actuator limited to `health`.** `application.yaml` sets the exposure and disables the `/actuator` list, and
  `EndpointTests` covers both. Spring Boot has no built-in `status` endpoint. The status is in the health response.
- **Role credentials name this repository.** The W3C role credentials have the `scope`
  `https://github.com/chain-of-trust-lab/rest-api`, which must equal `pipelineRun.repository`. Renaming or moving the
  repository means reissuing them from `../network/04.bootstrap`.
- **Run agent calls on the runner host, not in a `container:` job.** The agent's address and key are in
  `/etc/agent/url` and `/etc/agent/admin-api-key`, and a container does not mount these files. They are not GitHub
  secrets.
- **Each runner reaches only its own agent, over the private IP.** A runner cannot reach `<agent>.agents.goyes.info`.
- **Docker exists only on `build` and `deploy`.** The `build` and `test` runners have Gradle limits, which are no
  daemon, a 1 GB heap and one worker on a `t3.small`. The network repo's setup scripts install no JDK, so a Gradle
  job must provide one.
- **Runners are long-lived.** One job can affect the next, so do not trust Gradle caches or files left in the workspace
  as evidence.

## Testing changes

- Run `./gradlew test` for application and build changes.
- Test `.github/provenance/provenance.sh` with `bash -n`, `shellcheck` and a fake agent admin API. The script calls
  only the stage's own agent, with the key from `/etc/agent/admin-api-key`. `PROVENANCE_AGENT_DIR` overrides the
  directory.
- Never push to test the pipeline without being asked. A push to `main` runs the pipeline on the real runners and
  agents.
- Say plainly what ran locally, what ran on a real runner, and what has not run at all.
