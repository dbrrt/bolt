plugins {
    java
    application
}

repositories {
    mavenCentral()
}

dependencies {
    implementation("io.grpc:grpc-netty:1.81.0")
    implementation("io.grpc:grpc-stub:1.81.0")
}

tasks.withType<JavaCompile>().configureEach {
    options.release.set(21)
}

application {
    mainClass.set("Main")
}
