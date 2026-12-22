import
  std/[os, strutils, options, sequtils, tempfiles],
  chronos,
  chronos/asyncproc,
  unittest2,
  ../suggestapi,
  ../protocol/types,
  ./testhelpers

const inputLine =
  "def	skProc	hw.a	proc (){.noSideEffect, gcsafe.}	hw/hw.nim	1	5	\"\"	100"
const inputLineWithEndLine =
  "outline	skEnumField	system.bool.true	bool	basic_types.nim	46	15	\"\"	100	4	11"

suite "Nimsuggest tests":
  let
    helloWorldFile = paths.getCurrentDir() / "tests/projects/hw/hw.nim"
    project = createNimsuggest(helloWorldFile).waitFor
    nimSuggest = project.ns

  suiteTeardown:
    project.stop()

  test "Parsing qualified path":
    check parseQualifiedPath("a.b.c") == @["a", "b", "c"]
    check parseQualifiedPath("system.`..<`") == @["system", "`..<`"]

  test "Parsing suggest":
    check parseSuggestDef(inputLine).get[] ==
      Suggest(
        filePath: "hw/hw.nim".Path,
        qualifiedPath: @["hw", "a"],
        symkind: "skProc",
        line: 1,
        column: 5,
        doc: "",
        forth: "proc (){.noSideEffect, gcsafe.}",
        section: ideDef,
      )[]

  test "Parsing suggest with endLine":
    let res = parseSuggestDef(inputLineWithEndLine).get
    check res[] ==
      Suggest(
        filePath: "basic_types.nim".Path,
        qualifiedPath: @["system", "bool", "true"],
        symkind: "skEnumField",
        line: 46,
        column: 15,
        doc: "",
        forth: "bool",
        section: ideOutline,
        endLine: 4,
        endCol: 11,
      )[]

  test "test Nimsuggest.call":
    let res = waitFor nimSuggest.call("def", helloWorldFile, helloWorldFile, 2, 10)
    check res.len == 1
    check res.len == 1 and res[0].forth.contains("noSideEffect")

  test "test Nimsuggest.def":
    let res = waitFor nimSuggest.def(helloWorldFile, helloWorldFile, 2, 10)
    check res.len == 1
    check res.len == 1 and res[0].forth.contains("proc")

  test "test Nimsuggest.sug":
    let res = waitFor nimSuggest.sug(helloWorldFile, helloWorldFile, 2, 0)
    check res.len > 1
    check res.len > 1 and res[0].forth == "proc ()"

  test "test Nimsuggest.known":
    let res = waitFor nimSuggest.known(helloWorldFile)
    check res.len >= 1 and res[0].forth == "true"

  test "outlineFile uses outline2 when nimsuggest supports it":
    let res = waitFor nimSuggest.outlineFile(helloWorldFile)
    check res.len > 0
    for name in ["helloMacro", "helloProc", "Obj", "f"]:
      check res.anyIt(it.qualifiedPath[^1] == name)
    let command = if nsOutline2 in nimSuggest.capabilities:
      "outline2 "
    else:
      "outline "
    check project.lastCmd.startsWith(command)

  # test "test Nimsuggest.chk cancel more than one":
  #   let
  #     res1 = nimSuggest.chk(helloWorldFile, helloWorldFile)
  #     res2 = nimSuggest.chk(helloWorldFile, helloWorldFile)
  #   check res1.waitFor.len == 2
  #   check res2.waitFor.len == 0

suite "Nimsuggest project arguments":
  let
    server = "app".Path / "server.nim".Path
    cli = "tools".Path / "cli.nim".Path

  test "only the nimsuggest2 executable is nimsuggest2":
    check isNimsuggest2("nimsuggest2")
    check isNimsuggest2("nimsuggest2.exe")
    check isNimsuggest2(("bin" / "nimsuggest2").addFileExt(ExeExt))
    check not isNimsuggest2("")
    check not isNimsuggest2("nimsuggest")
    check not isNimsuggest2("nimsuggest20")
    check not isNimsuggest2("nimsuggest2-old")
    check not isNimsuggest2("nimsuggest2" / "nimsuggest")

  test "nimsuggest2 takes the other entry points":
    let nimsuggestPath = ("bin" / "nimsuggest2").addFileExt(ExeExt)
    check projectArgs(server, nimsuggestPath, @[server, cli]) == @[$server, $cli]

  test "another nimsuggest takes only the project file":
    let nimsuggestPath = ("bin" / "nimsuggest").addFileExt(ExeExt)
    check projectArgs(server, nimsuggestPath, @[server, cli]) == @[$server]

suite "Nimsuggest error handling":
  test "a dying nimsuggest fires the error callback exactly once":
    # Regression test for #428: markFailed fired errorCallback on every call,
    # so one crash triggered it once per failure path (closed socket in
    # processQueue + stdout EOF in watchExit) and the server restarted the
    # same project twice, concurrently. Suspend the child before issuing a
    # command so the command is in flight when the process is killed and both
    # paths run deterministically.
    let helloWorldFile = paths.getCurrentDir() / "tests/projects/hw/hw.nim"
    let project = createNimsuggest(helloWorldFile).waitFor
    let ns = project.ns
    var errorCount = 0
    project.errorCallback = some(
      proc(pr: Project) {.async: (raises: []).} =
        inc errorCount
    )

    discard project.process.suspend()
    let fut = ns.def(helloWorldFile, helloWorldFile, 2, 10)
    waitFor sleepAsync(200)
    discard project.process.kill()

    expect CatchableError:
      discard waitFor fut

    check waitUntil(errorCount >= 1)
    check not waitUntil(errorCount > 1, timeout = 300.milliseconds)

  test "a failed nimsuggest is stopped":
    # A failed project is never served again, and it doesn't count toward
    # maxNimsuggestProcesses, so its process has to go: a live one leaks, and
    # a dead one stays a zombie until it is waited for.
    let helloWorldFile = paths.getCurrentDir() / "tests/projects/hw/hw.nim"
    let project = createNimsuggest(helloWorldFile).waitFor
    var errorCount = 0
    project.errorCallback = some(
      proc(pr: Project) {.async: (raises: []).} =
        inc errorCount
    )

    discard project.process.kill()

    check waitUntil(errorCount == 1)
    check project.failed
    check waitUntil(project.isStopping)

  test "a missing nimsuggest binary fails the project":
    # getNimsuggestPathAndVersion passes "" when nimsuggest is not on the PATH
    let helloWorldFile = paths.getCurrentDir() / "tests/projects/hw/hw.nim"
    var errorCount = 0
    let project = createNimsuggest(
      helloWorldFile,
      "",
      "",
      proc(pr: Project) {.async: (raises: []).} =
        inc(errorCount),
    ).waitFor

    check errorCount == 1
    check project.failed
    check project.errorMessage.contains("Unable to find binary")
    check project.isStopping
    check project.process == nil

  test "a nimsuggest cancelled during startup is not reported":
    let helloWorldFile = paths.getCurrentDir() / "tests/projects/hw/hw.nim"
    var errorCount = 0
    # nimsuggest is spawned before createNimsuggest first waits, so it is
    # running and still starting up when cancelled
    let projectFut = createNimsuggest(
      helloWorldFile,
      "nimsuggest",
      "",
      proc(pr: Project) {.async: (raises: []).} =
        inc(errorCount),
    )

    check not projectFut.finished
    waitFor projectFut.cancelAndWait()
    check projectFut.cancelled
    check errorCount == 0

suite "Nimsuggest parallel build":
  let
    helloWorldFile = paths.getCurrentDir() / "tests/projects/hw/hw.nim"
    nimsuggest = findExe("nimsuggest")

  proc parallelBuildArgs(nimsuggestPath: string, parallelBuild: Option[int]): seq[string] =
    let project = createNimsuggest(
      helloWorldFile,
      nimsuggestPath,
      "",
      proc(pr: Project) {.async: (raises: []).} =
        discard,
      parallelBuild = parallelBuild,
    ).waitFor
    check not project.failed
    result = project.ns.args.filterIt(it.startsWith("--parallelBuild"))
    waitFor project.stopWait()

  test "the old nimsuggest never gets --parallelBuild":
    check parallelBuildArgs(nimsuggest, some 2).len == 0

  when not defined(windows):
    test "nimsuggest2 gets --parallelBuild only when it is set":
      let dir = createTempDir("nimsuggest2_", "")
      defer:
        removeDir(dir)
      let nimsuggest2 = dir / "nimsuggest2"
      createSymlink(nimsuggest, nimsuggest2)
      check parallelBuildArgs(nimsuggest2, some 2) == @["--parallelBuild:2"]
      check parallelBuildArgs(nimsuggest2, none int).len == 0
