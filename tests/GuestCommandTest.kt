// SPDX-License-Identifier: MIT
package dev.orcamobile.app

private fun expectFailure(block: () -> Unit, label: String) {
    check(runCatching(block).exceptionOrNull() is IllegalArgumentException) { "expected rejection: $label" }
    println("rejected $label")
}

fun main() {
    val binds = listOf("/proc" to "/proc", "/data/user/0/dev.orcamobile.app/files/data" to "/orca")
    val env = listOf("HOME" to "/orca/home", "PATH" to "/usr/local/bin:/usr/bin:/bin")
    val spec = GuestSpec("/data/app/lib/arm64/libproot.so", "/files/runtime/abc/rootfs", "/orca/state/worktrees/fix-login",
        binds, env, listOf("/usr/local/bin/node", "/engine/main.ts"))

    val argv = guestArguments(spec, "/data/app/lib/arm64/libproot-loader.so")
    check(argv == listOf(
        "/data/app/lib/arm64/libproot.so", "-0", "-r", "/files/runtime/abc/rootfs", "-w", "/orca/state/worktrees/fix-login",
        "-b", "/proc:/proc", "-b", "/data/user/0/dev.orcamobile.app/files/data:/orca",
        "/usr/bin/env", "-i", "HOME=/orca/home", "PATH=/usr/local/bin:/usr/bin:/bin",
        "/usr/local/bin/node", "/engine/main.ts",
    )) { argv.toString() }
    check(argv.none { it.isEmpty() })
    // Every host path stays one argv element even with spaces or shell metacharacters.
    val spaced = spec.copy(rootfs = "/files/runtime/a b/rootfs", argv = listOf("/bin/sh", "-c", "echo \$HOME; exit"))
    check(guestArguments(spaced, null)[3] == "/files/runtime/a b/rootfs")
    check(guestArguments(spaced, null).takeLast(2) == listOf("-c", "echo \$HOME; exit"))
    check("PROOT_LOADER" !in guestArguments(spec, null))

    expectFailure({ guestArguments(spec, null).also { } ; guestArguments(spec.copy(binds = listOf("/a:b" to "/x")), null) }, "colon in host path")
    expectFailure({ guestArguments(spec.copy(cwd = "orca"), null) }, "relative cwd")
    expectFailure({ guestArguments(spec.copy(argv = listOf("")), null) }, "empty argv element")
    expectFailure({ guestArguments(spec.copy(argv = listOf("/bin/sh\u0000x")), null) }, "NUL byte")
    expectFailure({ guestArguments(spec.copy(binds = listOf("/proc" to "proc")), null) }, "relative bind target")
    expectFailure({ guestArguments(spec.copy(env = listOf("A=B" to "x")), null) }, "equals in env name")
    println("GuestCommand: argv construction passed")
}
