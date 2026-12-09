plugins {
    kotlin("jvm") version "2.4.20"
    application
    id("org.jetbrains.kotlinx.rpc.plugin") version "0.11.0-grpc-190"
}

repositories {
    mavenCentral()
    maven("https://redirector.kotlinlang.org/maven/kxrpc-grpc")
}

dependencies {
    implementation("org.jetbrains.kotlinx:kotlinx-rpc-grpc-server:0.11.0-grpc-190")
    implementation("io.grpc:grpc-netty:1.81.0")
}

kotlin {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_21)
        optIn.add("kotlinx.rpc.internal.utils.ExperimentalRpcApi")
    }
}

tasks.withType<JavaCompile>().configureEach {
    options.release.set(21)
}

application {
    mainClass.set("MainKt")
}
