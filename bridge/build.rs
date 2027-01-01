// Compiles the Lean FFI glue (c/lean_glue.c) into this static library, so the
// Lean side links a single archive. Needs `lean` on PATH (or LEAN_PREFIX set)
// to find lean.h.

use std::{env, path::PathBuf, process::Command};

fn lean_prefix() -> PathBuf {
    if let Ok(p) = env::var("LEAN_PREFIX") {
        return PathBuf::from(p);
    }
    let out = Command::new("lean")
        .arg("--print-prefix")
        .output()
        .expect("`lean` not found: install it via elan or set LEAN_PREFIX");
    assert!(out.status.success(), "`lean --print-prefix` failed");
    PathBuf::from(String::from_utf8(out.stdout).unwrap().trim())
}

fn main() {
    println!("cargo:rerun-if-changed=c/lean_glue.c");
    println!("cargo:rerun-if-env-changed=LEAN_PREFIX");
    cc::Build::new()
        .file("c/lean_glue.c")
        .include(lean_prefix().join("include"))
        .flag_if_supported("-Wno-unused-parameter")
        .compile("lean_glue");

    // The glibc shim is only needed (and only valid) when linking against
    // Lean's bundled glibc sysroot on Linux.
    println!("cargo:rerun-if-changed=c/glibc_compat.c");
    let os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let target_env = env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();
    if os == "linux" && target_env == "gnu" {
        cc::Build::new()
            .file("c/glibc_compat.c")
            .std("c11")
            .compile("glibc_compat");
    }
}
