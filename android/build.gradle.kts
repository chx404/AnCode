import org.gradle.api.tasks.Delete

allprojects {
    repositories { google(); mavenCentral() }
}
val sharedBuildDir = rootProject.layout.projectDirectory.dir("../build")
rootProject.layout.buildDirectory.set(sharedBuildDir)
subprojects { layout.buildDirectory.set(sharedBuildDir.dir(name)) }
tasks.register<Delete>("clean") { delete(rootProject.layout.buildDirectory) }
