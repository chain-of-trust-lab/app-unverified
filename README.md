# rest-api

Kotlin and Spring Boot application used to demonstrate a verifiable identity chain in a CI/CD pipeline. It is a proof of
concept for the master thesis "Enhancing Software Supply Chain Security Through Verifiable Identity Chains and
Impersonation Prevention" (TU Berlin).

## Requirements

A JDK to start Gradle. Gradle downloads Java 25 for the build if it is missing.

## Usage

```shell
./gradlew test       # run the tests
./gradlew bootRun    # start the application on port 8080
```

Check that it is running:

```shell
curl http://localhost:8080/actuator/health
```

## Dependency pins

`gradle.lockfile` pins every dependency version, and `gradle/verification-metadata.xml` pins the SHA-256 of every file
Gradle downloads. After changing a dependency, a plugin or the Gradle version, regenerate them in this order:

```shell
./gradlew :dependencies --write-locks
./gradlew --write-verification-metadata sha256 dependencies test bootJar
```

The second command adds checksums for the files the build downloads, and keeps existing entries. Review both diffs
before committing, and never regenerate to get past a verification failure without finding out why a checksum changed.

The command line never downloads some files the IDE needs, such as the Gradle source zip and the Kotlin files bundled
with Gradle. If an IDE sync then fails with "Checksums are missing from verification metadata", check each file
against the checksum or signature its publisher provides, and add it to `verification-metadata.xml` by hand.

## License

Apache-2.0
