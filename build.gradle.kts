plugins {
    kotlin("jvm") version "2.3.21"
    kotlin("plugin.spring") version "2.3.21"
    id("org.springframework.boot") version "4.1.1"
    id("io.spring.dependency-management") version "1.1.7"
    id("org.cyclonedx.bom") version "3.4.1"
}

group = "com.github.chain-of-trust-lab"
version = "0.0.1-" + providers.exec {
    commandLine("git", "rev-parse", "--short=12", "HEAD")
}.standardOutput.asText.get().trim()
description = "rest-api"

java {
    toolchain {
        languageVersion = JavaLanguageVersion.of(25)
        vendor = JvmVendorSpec.ADOPTIUM
    }
}

dependencyLocking {
    lockAllConfigurations()
}

repositories {
    mavenCentral()
}

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-actuator")
    implementation("org.springframework.boot:spring-boot-starter-webmvc")
    implementation("org.jetbrains.kotlin:kotlin-reflect")
    implementation("tools.jackson.module:jackson-module-kotlin")
    testImplementation("org.springframework.boot:spring-boot-starter-webmvc-test")
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit5")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}

kotlin {
    compilerOptions {
        freeCompilerArgs.addAll("-Xjsr305=strict", "-Xannotation-default-target=param-property")
    }
}

tasks.withType<Test> {
    useJUnitPlatform()
}

tasks.jar {
    enabled = false
}

// a toolchain can only request a major version, so check the exact one here
val checkJdkVersion = tasks.register("checkJdkVersion") {
    val launcher = javaToolchains.launcherFor(java.toolchain)
    val expected = file(".java-version").readText().trim()
    doLast {
        val actual = launcher.get().metadata.javaRuntimeVersion
        check(actual.startsWith("$expected+")) { "Expected JDK $expected from .java-version, but found $actual" }
    }
}

tasks.compileKotlin {
    dependsOn(checkJdkVersion)
}

tasks.cyclonedxDirectBom {
    includeConfigs = listOf("runtimeClasspath")
}

// the serial number and timestamp would change the package digest on every build
tasks.cyclonedxBom {
    includeBomSerialNumber = false
    doLast {
        val sbom = jsonOutput.get().asFile
        sbom.writeText(sbom.readText().replace(Regex("""\s*"timestamp"\s*:\s*"[^"]*",?"""), ""))
    }
}
