# AGENTS.md

Shared rules: read `../home/AGENTS.md` first.

This repository is the source of the Provisioning image: the one fixed image that every Environment runs after
`create.sh`, until the first Deploy. It is not a target app and has no agents, no runners and no Delivery Pipeline. See
`../home/docs/adr/0013-provisioning-image-and-infrastructure-flavors.md`.

It was `rest-api`, the first pipeline application. Its code is a copy of `app-baseline` without signing.

## Image

The workflow `.github/workflows/image.yml`, "Provisioning image", runs only by hand (`workflow_dispatch`), on GitHub's
standard runners. It tests the package, builds the image, starts it, checks `/actuator/health` and `/greeting`, and pushes
it to `ghcr.io/chain-of-trust-lab/app-unverified` with the tags `0.0.1-<12-character commit SHA>` and `provisioning`.

The Environment pins the image by digest in `network/05.environment/variables.tf` (`initial_image`), never by tag. The
package is public, so the pull needs no secret. A new image reaches AWS only when someone changes that digest and
rebuilds the Environment.

## Stack

Kotlin 2.3, Spring Boot 4.1 with Web MVC and Actuator, a Java 25 toolchain and the Gradle 9.9 wrapper. Only
`/actuator/health` is exposed. `GET /greeting` answers "Hello from app-unverified, provisioned without a pipeline".

```shell
./gradlew test
./gradlew bootRun
```

When you change code that `app-baseline` shares, copy the change there and into `app-verified` and `app-peer`.
