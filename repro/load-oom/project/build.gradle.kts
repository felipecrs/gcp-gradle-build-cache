import org.gradle.api.file.RegularFileProperty
import org.gradle.api.provider.Property
import org.gradle.api.tasks.CacheableTask
import org.gradle.api.tasks.Input
import org.gradle.api.tasks.OutputFile

// Writes sizeMb MiB of incompressible (random) data, so the packed cache entry is
// about as big as the output file itself.
@CacheableTask
abstract class GenerateTask : DefaultTask() {
    @get:Input
    abstract val sizeMb: Property<Int>

    @get:OutputFile
    abstract val outputFile: RegularFileProperty

    init {
        outputFile.convention(project.layout.buildDirectory.file("generated.bin"))
    }

    @TaskAction
    fun generate() {
        val random = java.util.Random(42)
        val buffer = ByteArray(8 * 1024 * 1024)
        outputFile.get().asFile.outputStream().buffered().use { out ->
            var remaining = sizeMb.get() * 1024 * 1024L
            while (remaining > 0) {
                random.nextBytes(buffer)
                val chunk = minOf(buffer.size.toLong(), remaining).toInt()
                out.write(buffer, 0, chunk)
                remaining -= chunk
            }
        }
    }
}

tasks.register<GenerateTask>("generate") {
    sizeMb.set(providers.gradleProperty("sizeMb").get().toInt())
}