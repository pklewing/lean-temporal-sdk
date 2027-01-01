import Lake
open Lake DSL System

package «lean-temporal-sdk» where
  version := v!"0.3.0"
  leanOptions := #[⟨`autoImplicit, false⟩]

require protobuf from git "https://github.com/Lean-zh/protobuf" @ "v0.4.0"

/-- The bridge's static library, relative to the package directory; built by
`cargo build --release` in `bridge/` (Rust bridge over Temporal Core plus the
Lean FFI glue). -/
def bridgeLib : FilePath := "bridge" / "target" / "release" / "libtemporal_lean_bridge.a"

/-- Files the bridge is built from: a change to one of them (or to the Lean
toolchain, whose `lean.h` the glue includes) reruns cargo. -/
def bridgeSources (dir : FilePath) : IO (Array FilePath) := do
  let tree (sub : FilePath) : IO (Array FilePath) := do
    if !(← (dir / sub).isDir) then return #[]
    (dir / sub).walkDir
  let files := (← tree "src") ++ (← tree "c")
  let files ← files.filterM fun f => return !(← f.isDir)
  return #[dir / "Cargo.toml", dir / "Cargo.lock", dir / "build.rs"] ++
    files.qsort (·.toString < ·.toString)

/-- The Rust bridge, built by Lake: `lake build bridge` runs
`cargo build --release --locked --quiet` in `bridge/` unless the library is up to
date with its sources and the Lean toolchain (traced in
`libtemporal_lean_bridge.a.trace`). Needs `cargo` on `PATH`. -/
target bridge pkg : FilePath := do
  let dir := pkg.dir / "bridge"
  let srcJobs ← (← bridgeSources dir).mapM (inputTextFile ·)
  (Job.collectArray srcJobs "bridge sources").mapM fun _ => do
    addLeanTrace
    let lib := pkg.dir / bridgeLib
    buildFileUnlessUpToDate' lib do
      let lean ← getLeanInstall
      proc {
        cmd := "cargo", args := #["build", "--release", "--locked", "--quiet"], cwd := dir
        env := #[("LEAN_PREFIX", lean.sysroot.toString)] }
    return lib

/-- macOS SDK path (`xcrun --show-sdk-path`). Lean's bundled clang links
against Lean's own minimal sysroot, which has no Apple frameworks, so the
SDK has to be named explicitly. -/
def macSdkPath : IO FilePath := do
  let out ← IO.Process.output { cmd := "xcrun", args := #["--show-sdk-path"] }
  if out.exitCode != 0 then
    throw <| IO.userError s!"`xcrun --show-sdk-path` failed (install the Xcode command line tools): {out.stderr}"
  return out.stdout.trimAscii.toString

/-- The native libraries the bridge needs, as link arguments. macOS: the SDK's
frameworks the Rust standard library and Core need (from `cargo rustc --
--print native-static-libs`), found through `-F`/`-L` search paths, which
lld also uses to resolve the libraries they re-export (CoreFoundation
re-exports libobjc, libiconv re-exports libcharset). Linux: the toolchain's
static libunwind, which the Rust standard library unwinds with (Lean links
against its own glibc sysroot; `-lrt -lpthread -lm -ldl` are already in
Lean's link flags). libc and libm come with libSystem or glibc. -/
def nativeLinkArgs (leanSysroot : FilePath) : IO (Array String) := do
  if Platform.isOSX then
    let sdk ← macSdkPath
    return #[s!"-F{sdk}/System/Library/Frameworks", s!"-L{sdk}/usr/lib",
      "-framework", "CoreFoundation", "-framework", "Security",
      "-framework", "SystemConfiguration", "-framework", "IOKit", "-liconv"]
  else
    return #[(leanSysroot / "lib" / "libunwind.a").toString]

/-- The native link arguments in a response file, `.lake/build/link.rsp`,
passed on as the link input `@<file>`. Lake passes a library's
`moreLinkObjs` to executables only as files, never as flags, and clang
expands `@file` arguments, also inside Lake's own response file. Rewritten
(and traced by content) when the arguments change, e.g. another SDK. -/
target nativeLinkArgsFile pkg : FilePath := do
  let rsp := pkg.buildDir / "link.rsp"
  let text := String.join ((← nativeLinkArgs (← getLeanInstall).sysroot).toList.map fun a => s!"\"{a}\"\n")
  IO.FS.createDirAll pkg.buildDir
  if (← rsp.pathExists) then
    if (← IO.FS.readFile rsp) != text then IO.FS.writeFile rsp text
  else IO.FS.writeFile rsp text
  let job ← inputTextFile rsp
  job.mapM fun f => return (FilePath.mk ("@" ++ f.toString))

/-- What an executable that imports `Temporal` links besides its Lean code:
the bridge, then the native libraries it needs. Lake passes a library's
`moreLinkObjs` to every executable that imports it, in this package and in
packages that `require` it, so they need no link arguments of their own. -/
def bridgeLinkObjs : TargetArray FilePath := #[bridge, nativeLinkArgsFile]

@[default_target]
lean_lib Temporal where
  globs := #[.andSubmodules `Temporal]
  moreLinkObjs := bridgeLinkObjs

/-- The modules that need no bridge: workflows, the interpreter and the test
harness (`Temporal.Testing`). Declared after `Temporal`, so Lake counts these
modules as this library's (for a module in several libraries, the last one
declared wins), and an executable that imports only them links no bridge
and runs no cargo. Built as part of `Temporal` too. -/
lean_lib TemporalPure where
  globs := #[.andSubmodules `Temporal.Proto, `Temporal.Payload, `Temporal.Failure,
    `Temporal.JsonDefaults, `Temporal.JsonRoundTrip, `Temporal.Codec, `Temporal.Random,
    `Temporal.Workflow, `Temporal.Machine, `Temporal.MachineTheorems, `Temporal.Testing]

/-- Example workflows and activities, shared by `greeting-worker` and
`replay-test`. -/
lean_lib Examples where
  roots := #[`Examples.GreetingWorkflows]

lean_exe «greeting-worker» where
  root := `Examples.Greeting

/-- Replays recorded histories (`Tests/histories/*.binpb`) against the
example workflows; see `Tests/Replay.lean`. -/
lean_exe «replay-test» where
  root := `Tests.Replay

/-- Client integration test against a running example worker; see
`Tests/Client.lean`. -/
lean_exe «client-test» where
  root := `Tests.Client

/-- The harness tests alone: imports only `Temporal.Testing`, so
it links no bridge (CI checks its symbols). `lake test` runs them as well. -/
lean_exe «harness-test» where
  root := `Tests.HarnessMain

lean_lib Tests where
  globs := #[.submodules `Tests]

@[test_driver]
lean_exe «temporal-test» where
  root := `Tests.Main
