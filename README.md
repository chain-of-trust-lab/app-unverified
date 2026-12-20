# rest-api

rest-api is a Kotlin and Spring Boot application that demonstrates a Verifiable identity chain in a CI/CD pipeline. It
is a proof of concept for the master thesis "Enhancing Software Supply Chain Security Through Verifiable Identity Chains
and Impersonation Prevention" at TU Berlin.

## Requirements

Gradle needs a JDK to start. If Java 25 is missing, Gradle downloads it for the build.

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
Gradle downloads. After you change a dependency, a plugin or the Gradle version, regenerate them in this order:

```shell
./gradlew :dependencies --write-locks
./gradlew --write-verification-metadata sha256 dependencies test bootJar
```

The second command adds checksums for the files the build downloads and keeps the existing entries. Review both diffs
before you commit. Never regenerate the pins to get past a verification failure without finding out why a checksum
changed.

The command line never downloads some files the IDE needs, such as the Gradle source zip and the Kotlin files bundled
with Gradle. If an IDE sync then fails with "Checksums are missing from verification metadata", check each file against
the checksum or signature its publisher provides. Then add it to `verification-metadata.xml` by hand.

## License

Apache-2.0
