import org.gradle.api.file.RegularFileProperty
import org.gradle.api.provider.Property
import org.gradle.api.tasks.CacheableTask
import org.gradle.api.tasks.Input
import org.gradle.api.tasks.Internal
import org.gradle.api.tasks.OutputFile

// Holds the fill for the rest of the build, so the cache store runs with this
// much heap already occupied, like a real build's own working set does.
object HeapFill {
    val held = mutableListOf<ByteArray>()
}

// Writes sizeMb MiB of incompressible (random) data, so the packed cache entry is
// about as big as the output file itself.
@CacheableTask
abstract class GenerateTask : DefaultTask() {
    @get:Input
    abstract val sizeMb: Property<Int>

    // Not an @Input: the fill must not change the cache key, or the load phases
    // would miss the entries the store phases wrote.
    @get:Internal
    abstract val fillMb: Property<Int>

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
        val fill = fillMb.get()
        if (fill > 0) {
            HeapFill.held += ByteArray(fill * 1024 * 1024)
        }
    }
}

tasks.register<GenerateTask>("generate") {
    sizeMb.set(providers.gradleProperty("sizeMb").get().toInt())
    fillMb.set(providers.gradleProperty("fillMb").orElse("0").get().toInt())
}