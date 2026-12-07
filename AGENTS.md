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
`.github/workflows/pipeline.yml` ("Delivery Pipeline") runs nine jobs in a chain (table below). Each job runs on its
stage's self-hosted runner (`build`, `test`, `deliver` or `deploy`), so the jobs of a stage share one machine. Build
Package runs in a `gradle:9.9.1-jdk25` container pinned by digest, with the runner's Gradle limits passed on the command
line and the Gradle home inside the container. The test jobs are placeholders: they write a small report naming the
artifact, with result Passed.
Every job except Build Package verifies its predecessor credential and issues its own through
`.github/provenance/provenance.sh` (bash, curl and jq): `await`/`predecessor` request the run's last credential from the
project agent and verify it, `chain` does that for the whole chain at the deploy gate, and `issue` builds the next
credential (artifact, inputs, `previousCredential`, `pipelineRun` taken from the predecessor and the run) and offers it.
The project controller (`github.com/chain-of-trust-lab/project-controller`) decides what it accepts and shows.
The script checks that ACA-Py verified the presentation, that the project agent's DID signed it, the type, the run
(`pipelineRun` including the workflow digest read from git), the artifact digest the job holds, each issuer's role
credential from `ORGANIZATION_DID` with `scope` equal to the repository URL, and every link digest. `ORGANIZATION_DID` is
a repository variable, the trust anchor; the jobs fail if it is unset. The script has only run against a fake agent.
`.github/workflows/agents.yml` ("Agent Check", run by hand) checks on each runner host that the job reaches its own
agent through `/etc/agent/url` and `/etc/agent/admin-api-key`, and that the agent has an active connection to the
project agent.
Deliver Package uploads the built jar to GitHub Packages with `curl` and reads it back, so the published file is the
built one. Build Image downloads it from there, checks its digest and builds the image. The image digest is the manifest
digest that `crane digest --tarball` computes from the `docker save` tarball. Build Image, Test Image and Deliver Image
compute it with the same pinned crane (`.github/actions/crane`), and Deliver Image checks that `crane push` and the
registry give the same digest. Deliver Image pushes because the `deliver` runner has no Docker. A version can be
published only once, so re-running the workflow for the same commit fails at Deliver Package. A re-run is also a new
run attempt, which needs a new Source committed credential.
Deploy waits up to 4 hours for the Image approved credential, verifies the whole chain, runs `kubectl set image` by
digest on Deployment `rest-api` (container `rest-api`, namespace `production`, kubeconfig
`/etc/production/kubeconfig` on the deploy runner), waits for the rollout and checks that every running pod has the
approved digest before it issues Image deployed.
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

## Pipeline

Each step verifies, works, then attests. A step that issues a VC links it to the previous VC by hash and to its
artifact by digest. A stage receives only its predecessor's credential, plus its issuer's role credential.

| Stage (runner label) | Job                                  | Verifies first                                  | Issues                                                        |
|----------------------|--------------------------------------|-------------------------------------------------|---------------------------------------------------------------|
| Outside the pipeline | `attestor source-committed`          | The run builds the maintainer's commit          | Source committed                                              |
| `build`              | Verify Source                        | Source committed for this run and commit (waits up to 1 h) |                                                    |
| `build`              | Build Package (container)            |                                                 |                                                               |
| `build`              | Attest Package                       | Source committed, jar and unit-test report digests | Package built: commit, SBOM, unit-test report and jar digests |
| `test`               | Test Package (placeholder)           | Package built, jar digest                       | Package tested                                                |
| `deliver`            | Deliver Package                      | Package tested, jar digest                      | Package published                                             |
| `build`              | Build Image                          | Package published, its location, jar digest     | Image built                                                   |
| `test`               | Test Image (placeholder)             | Image built, image digest                       | Image tested                                                  |
| `deliver`            | Deliver Image                        | Image tested, image digest                      | Image published                                               |
| Outside the pipeline | `attestor approve`                   | Image published                                 | Image approved                                                |
| `deploy`             | Deploy                               | Full chain, once approved (waits up to 4 h)     | Image deployed (Production)                                   |

The two credentials outside the pipeline are issued by people with `github.com/chain-of-trust-lab/attestor`, from the
maintainer and approver agents. A push to `main` starts a run, and Verify Source waits for it: the maintainer then runs
`attestor source-committed` with the run id and the pushed commit. Once Deliver Image is done, the release approver runs
`attestor approve` with the same run id while Deploy waits. Its README has the commands.

Not done yet: revocation and policy checks at the deploy gate, real tests, checking `/app/app.jar` in the image.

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
- **Role credentials name this repository.** The W3C role credentials have `scope` `https://github.com/chain-of-trust-lab/rest-api`, which must equal
  `pipelineRun.repository`. Renaming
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
- Test `.github/provenance/provenance.sh` with `bash -n`, `shellcheck` and a fake agent admin API: it calls only the
  stage's own agent, with the key from `/etc/agent/admin-api-key` (override the directory with `PROVENANCE_AGENT_DIR`).
- Never push to test the pipeline without being asked: a push to `main` runs it on the real runners and agents.
- Say plainly what ran locally, what ran on a real runner, and what has not run at all.
