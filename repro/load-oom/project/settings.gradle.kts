pluginManagement {
    repositories {
        // The plugin jar built from the commit under test, published by the runner.
        maven { url = uri("__PLUGIN_REPO__") }
        gradlePluginPortal()
        mavenCentral()
    }
}

plugins {
    id("androidx.build.gradle.gcpbuildcache") version "1.0.2"
}

buildCache {
    local {
        // Force every second build to go through the remote cache.
        isEnabled = false
    }
    remote(androidx.build.gradle.gcpbuildcache.GcpBuildCache::class) {
        projectId = "repro-project"
        bucketName = "__BUCKET__"
        credentials = androidx.build.gradle.gcpbuildcache.ExportedKeyGcpCredentials(
            File("/work/fake-service-account.json")
        )
        isPush = true
        isEnabled = true
    }
}

rootProject.name = "cache-oom-repro"