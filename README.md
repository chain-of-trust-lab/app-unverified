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

## License

Apache-2.0
