// SPDX-License-Identifier: MIT
package dev.orcamobile.app

/**
 * Pure builder for the PRoot launcher argv. No Android imports so the exact
 * argument vector is unit-testable on a plain JVM.
 */
internal data class GuestSpec(
    val executable: String,
    val rootfs: String,
    val cwd: String,
    val binds: List<Pair<String, String>>,
    val env: List<Pair<String, String>>,
    val argv: List<String>,
)

internal fun guestArguments(spec: GuestSpec, loader: String?): List<String> {
    require(spec.executable.isNotEmpty() && spec.rootfs.isNotEmpty() && spec.cwd.startsWith("/")) {
        "invalid guest spec"
    }
    require(spec.argv.isNotEmpty()) { "missing guest program" }
    for (value in listOf(spec.executable, spec.rootfs, spec.cwd) + spec.binds.flatMap { listOf(it.first, it.second) } +
        spec.env.flatMap { listOf(it.first, it.second) } + spec.argv) {
        require(value.isNotEmpty() && '\u0000' !in value) { "invalid guest argument" }
    }
    // PRoot splits -b on ':' and -w is a guest path; refuse values that would change meaning.
    val hostValues = listOf(spec.executable, spec.rootfs) + spec.binds.flatMap { listOf(it.first, it.second) }
    require(hostValues.none { ':' in it }) { "ambiguous path separator" }
    require(spec.binds.all { it.second.startsWith("/") }) { "bind destination must be absolute" }
    require(spec.env.none { '=' in it.first }) { "invalid environment name" }

    val arguments = ArrayList<String>(8 + spec.binds.size * 2 + spec.env.size * 2 + spec.argv.size)
    arguments += spec.executable
    arguments += listOf("-0", "-r", spec.rootfs, "-w", spec.cwd)
    for ((host, guest) in spec.binds) arguments += listOf("-b", "$host:$guest")
    arguments += "/usr/bin/env"
    arguments += "-i"
    for ((name, value) in spec.env) arguments += "$name=$value"
    arguments += spec.argv
    // PROOT_LOADER must be in the child environment, not argv: PRoot reads it itself.
    if (loader != null) require(loader.isNotEmpty() && '\u0000' !in loader) { "invalid loader" }
    return arguments
}
