{.push raises: [], gcsafe.}

import
  std/[strutils, strformat, times, deques, sets, os, sequtils, options],
  chronos,
  chronos/asyncproc,
  chronicles,
  ./protocol/enums,
  ./utils,
  ./protocol/types

const REQUEST_TIMEOUT* = 120000
const NIMSUGGEST_STARTUP_TIMEOUT* = 60000
const HighestSupportedNimSuggestProtocolVersion = 4

# copied from Nim repo
type
  PrefixMatch* {.pure.} = enum
    None ## no prefix detected
    Abbrev ## prefix is an abbreviation of the symbol
    Substr ## prefix is a substring of the symbol
    Prefix ## prefix does match the symbol

  IdeCmd* = enum
    ideNone
    ideSug
    ideCon
    ideDef
    ideUse
    ideDus
    ideChk
    ideMod
    ideHighlight
    ideOutline
    ideOutline2
    ideKnown
    ideMsg
    ideProject
    ideType
    ideDeclaration
    ideExpand

  NimsuggestError* = object of CatchableError
    ## A nimsuggest request failed: the connection dropped, nimsuggest crashed,
    ## or its output could not be parsed.

  ProjectCallback* = proc(self: Project): Future[void] {.async: (raises: []).}

  Suggest* = ref object
    section*: IdeCmd
    qualifiedPath*: seq[string] # part of 'qualifiedPath'
    filePath*: Path
    line*: int # Starts at 1
    column*: int # Starts at 0
    doc*: string # Not escaped (yet)
    forth*: string # type
    quality*: int # matching quality
    isGlobal*: bool # is a global variable
    contextFits*: bool # type/non-type context matches
    prefix*: PrefixMatch
    symkind*: string
    scope*, localUsages*, globalUsages*: int # more usages is better
    tokenLen*: int
    version*: int
    endLine*: int
    endCol*: int
    inlayHintInfo*: SuggestInlayHint

  SuggestCall* = ref object
    commandString: string
    future: Future[seq[Suggest]].Raising([CancelledError, NimsuggestError])
    command: string

  SuggestInlayHintKind* = enum
    sihkType = "Type"
    sihkParameter = "Parameter"
    sihkException = "Exception"

  SuggestInlayHint* = ref object
    kind*: SuggestInlayHintKind
    line*: int # Starts at 1
    column*: int # Starts at 0
    label*: string
    paddingLeft*: bool
    paddingRight*: bool
    allowInsert*: bool
    tooltip*: string

  NimsuggestImpl* = object
    checkProjectInProgress*: bool
    needsCheckProject*: bool
    stale*: bool
    successfullCall*: bool
    port*: int
    root: Path
    requestQueue: Deque[SuggestCall]
    processing: bool
    protocolVersion*: int
    capabilities*: set[NimsuggestCapability]
    nimsuggestPath*: string
    version*: string
    args*: seq[string]
    project*: Project

  Nimsuggest* = ref NimsuggestImpl

  Project* = ref object
    ns*: Nimsuggest
    file*: Path
    nimblePaths*: Path #empty when the project is not in a package
    nimblePathsTime*: Time #when the nimsuggest started
    nimblePathsContent*: string #empty when there was no nimble.paths
    process*: AsyncProcessRef
    errorCallback*: Option[ProjectCallback]
    errorMessage*: string
    failed*: bool
    lastCmd*: string
    lastCmdDate*: Option[DateTime]
    stopping: Future[void].Raising([])

template benchmark(benchmarkName: string, code: untyped) =
  block:
    debug "Started...", benchmark = benchmarkName
    let t0 = epochTime()
    code
    let elapsed = epochTime() - t0
    let elapsedStr = elapsed.formatFloat(format = ffDecimal, precision = 3)
    debug "CPU Time", benchmark = benchmarkName, time = elapsedStr

func nimSymToLSPKind*(suggest: Suggest): CompletionItemKind =
  case suggest.symkind
  of "skConst": CompletionItemKind.Value
  of "skEnumField": CompletionItemKind.Enum
  of "skForVar": CompletionItemKind.Variable
  of "skIterator": CompletionItemKind.Keyword
  of "skLabel": CompletionItemKind.Keyword
  of "skLet": CompletionItemKind.Value
  of "skMacro": CompletionItemKind.Snippet
  of "skMethod": CompletionItemKind.Method
  of "skParam": CompletionItemKind.Variable
  of "skProc": CompletionItemKind.Function
  of "skResult": CompletionItemKind.Value
  of "skTemplate": CompletionItemKind.Snippet
  of "skType": CompletionItemKind.Class
  of "skVar": CompletionItemKind.Field
  of "skFunc": CompletionItemKind.Function
  else: CompletionItemKind.Property

func nimSymToLSPSymbolKind*(suggest: string): SymbolKind =
  case suggest
  of "skConst": SymbolKind.Constant
  of "skEnumField": SymbolKind.EnumMember
  of "skField": SymbolKind.Field
  of "skIterator": SymbolKind.Function
  of "skConverter": SymbolKind.Function
  of "skLet": SymbolKind.Variable
  of "skMacro": SymbolKind.Function
  of "skMethod": SymbolKind.Method
  of "skProc": SymbolKind.Function
  of "skTemplate": SymbolKind.Function
  of "skType": SymbolKind.Class
  of "skVar": SymbolKind.Variable
  of "skFunc": SymbolKind.Function
  else: SymbolKind.Function

func nimSymDetails*(suggest: Suggest): string =
  case suggest.symkind
  of "skConst":
    "const " & suggest.qualifiedPath.join(".") & ": " & suggest.forth
  of "skEnumField":
    "enum " & suggest.forth
  of "skForVar":
    "for var of " & suggest.forth
  of "skIterator":
    suggest.forth
  of "skLabel":
    "label"
  of "skLet":
    "let of " & suggest.forth
  of "skMacro":
    "macro"
  of "skMethod":
    suggest.forth
  of "skParam":
    "param"
  of "skProc":
    suggest.forth
  of "skResult":
    "result"
  of "skTemplate":
    suggest.forth
  of "skType":
    "type " & suggest.qualifiedPath.join(".")
  of "skVar":
    "var of " & suggest.forth
  else:
    suggest.forth

#const failedToken = "::Failed::"

proc parseQualifiedPath*(input: string): seq[string] =
  result = @[]
  var
    item = ""
    escaping = false

  for c in input:
    if c == '`':
      item = item & c
      escaping = not escaping
    elif escaping:
      item = item & c
    elif c == '.':
      result.add item
      item = ""
    else:
      item = item & c

  if item != "":
    result.add item

proc parseSuggestDef*(line: string): Option[Suggest] {.raises: [ValueError].} =
  let tokens = line.split('\t')
  if tokens.len < 8:
    error "Failed to parse: ", line = line
    return none(Suggest)
  var sug = Suggest(
    qualifiedPath: tokens[2].parseQualifiedPath,
    filePath: tokens[4].Path,
    line: parseInt(tokens[5]),
    column: parseInt(tokens[6]),
    doc: tokens[7].unescape(),
    forth: tokens[3],
    symkind: tokens[1],
    section: parseEnum[IdeCmd]("ide" & capitalizeAscii(tokens[0])),
  )
  if tokens.len == 11:
    sug.endLine = parseInt(tokens[9])
    sug.endCol = parseInt(tokens[10])
  some sug

proc parseSuggestInlayHint*(line: string): SuggestInlayHint {.raises: [ValueError].} =
  let tokens = line.split('\t')
  if tokens.len < 8:
    error "Failed to parse: ", line = line
    raise newException(ValueError, fmt "Failed to parse line {line}")
  result = SuggestInlayHint(
    kind: parseEnum[SuggestInlayHintKind](capitalizeAscii(tokens[0])),
    line: parseInt(tokens[1]),
    column: parseInt(tokens[2]),
    label: tokens[3],
    paddingLeft: parseBool(tokens[4]),
    paddingRight: parseBool(tokens[5]),
    allowInsert: parseBool(tokens[6]),
    tooltip: tokens[7],
  )

proc name*(sug: Suggest): string =
  return sug.qualifiedPath[^1]

func isStopping*(self: Project): bool =
  self.stopping != nil

proc shutdownImpl(self: Project) {.async: (raises: []).} =
  # do not call concurrently; concurrent `waitForExit` crash
  debug "Stopping nimsuggest for ", root = self.file
  if self.process != nil:
    await shutdownChildProcess(self.process)

proc stopWait*(self: Project): Future[void].Raising([]) =
  self.errorCallback = none(ProjectCallback)
  if self.stopping == nil:
    self.stopping = self.shutdownImpl()
  self.stopping

proc stop*(self: Project) =
  asyncSpawn self.stopWait()

proc markFailed(
    self: Project, errMessage: string
): Future[void] {.async: (raises: []).} =
  if self.failed or self.isStopping():
    return
  self.failed = true
  self.errorMessage = errMessage
  if self.errorCallback.isSome:
    await self.errorCallback.get()(self)
  await self.stopWait()

proc detectNimsuggestVersion(
    root: Path, nimsuggestPath: string, workingDir: Path
): Future[int] {.
    async: (raises: [CancelledError, AsyncProcessError, AsyncStreamError, ValueError])
.} =
  let (output, exitCode) = await runProcess(
    nimsuggestPath, @[root.string, "--info:protocolVer"], workingDir.string
  )
  let line = output.splitLines()[0]
  if exitCode != 0 or line == "":
    # older versions of NimSuggest don't support the --info:protocolVer option
    # use protocol version 3 with them
    3
  else:
    parseInt(line)

proc getNimsuggestCapabilities*(
    nimsuggestPath: string
): Future[set[NimsuggestCapability]] {.
    async: (raises: [CancelledError, AsyncProcessError, AsyncStreamError])
.} =
  proc parseCapability(c: string): Option[NimsuggestCapability] =
    debug "Parsing nimsuggest capability", capability = c
    try:
      result = some(parseEnum[NimsuggestCapability](c))
    except:
      debug "Capability not supported. Ignoring.", capability = c
      result = none(NimsuggestCapability)

  let (output, exitCode) = await runProcess(nimsuggestPath, @["--info:capabilities"])
  if exitCode == 0:
    # older versions of NimSuggest don't support the --info:capabilities option
    for cap in output.splitLines()[0].split(" ").mapIt(parseCapability(it)):
      if cap.isSome:
        result.incl(cap.get)

proc watchExit(project: Project) {.async: (raises: []).} =
  var message = "Nimsuggest exited."
  try:
    discard await project.process.stdoutStream.read()
  except CancelledError:
    return
  except AsyncStreamError as exc:
    message = exc.msg
  debug "Nimsuggest exited", root = project.file, message = message
  await project.markFailed(message)

proc newProject(root: Path, nimsuggestPath, version: string): Project =
  result = Project(file: root)
  result.ns = Nimsuggest(
    requestQueue: Deque[SuggestCall](),
    root: root,
    nimsuggestPath: nimsuggestPath,
    version: version,
    project: result,
  )

proc failedProject*(root: Path, errorMessage: string): Project =
  result = newProject(root, "", "")
  result.failed = true
  result.errorMessage = errorMessage

proc isNimsuggest2*(nimsuggestPath: string): bool =
  nimsuggestPath.splitFile.name == "nimsuggest2"

proc projectArgs*(
    root: Path, nimsuggestPath: string, otherProjects: seq[Path]
): seq[string] =
  result = @[root.string]
  if isNimsuggest2(nimsuggestPath):
    for other in otherProjects:
      if other != root:
        result.add other.string

func parallelBuildArgs*(
    nimsuggestPath: string, parallelBuild: Option[int]
): seq[string] =
  if parallelBuild.get(0) > 0 and isNimsuggest2(nimsuggestPath):
    result.add("--parallelBuild:" & $parallelBuild.get())

func startupWait*(nimsuggestPath: string, startupTimeout: int): chronos.Duration =
  if isNimsuggest2(nimsuggestPath):
    InfiniteDuration
  else:
    chronos.milliseconds(startupTimeout)

proc createNimsuggest*(
    root: Path,
    nimsuggestPath: string,
    version: string,
    errorCallback: ProjectCallback,
    workingDir = paths.getCurrentDir(),
    enableLog: bool = false,
    enableExceptionInlayHints: bool = false,
    maxMemory: Option[int] = none int,
    startupTimeout = NIMSUGGEST_STARTUP_TIMEOUT,
    otherProjects: seq[Path] = @[],
    parallelBuild: Option[int] = none int,
): Future[Project] {.async: (raises: [CancelledError]).} =
  ## A nimsuggest that does not start is returned failed
  result = newProject(root, nimsuggestPath, version)
  result.errorCallback = some errorCallback
  let ns = result.ns
  if nimsuggestPath == "":
    error "Unable to start nimsuggest. Unable to find binary on the $PATH",
      root = root, workingDir = workingDir
    await result.markFailed "Unable to start nimsuggest. Unable to find binary on the $PATH"
    return
  var
    started = false
    failure = "Unable to start nimsuggest."
  try:
    let ext = root.splitFile.ext
    let isNimble = ext == ".nimble"
    let isNimScript = ext == ".nims" or isNimble
    var extraArgs = newSeq[string]()
    if isNimScript:
      extraArgs.add("--import: system/nimscript")
    #Nimsuggest crashes when including the file. 
    if isNimble:
      let nimScriptApiPath = getNimScriptAPITemplatePath()
      extraArgs.add("--include: " & nimScriptApiPath)

    info "Starting nimsuggest",
      root = root, path = nimsuggestPath, workingDir = workingDir

    ns.protocolVersion = await detectNimsuggestVersion(root, nimsuggestPath, workingDir)
    if ns.protocolVersion > HighestSupportedNimSuggestProtocolVersion:
      ns.protocolVersion = HighestSupportedNimSuggestProtocolVersion
    var args =
      projectArgs(root, nimsuggestPath, otherProjects) &
      @["--v" & $ns.protocolVersion, "--autobind"] & extraArgs
    if ns.protocolVersion >= 4:
      args.add("--clientProcessId:" & $getCurrentProcessId())
    if enableLog:
      args.add("--log")
    ns.capabilities = await getNimsuggestCapabilities(nimsuggestPath)
    debug "Nimsuggest Capabilities", capabilities = ns.capabilities
    if maxMemory.isSome:
      if nsMaxMemory in ns.capabilities:
        args.add("--maxMemory:" & $maxMemory.get())
      else:
        warn "ignoring nimsuggestMaxMemory: nimsuggest has no --maxMemory support"
    args.add(parallelBuildArgs(nimsuggestPath, parallelBuild))
    if nsExceptionInlayHints in ns.capabilities:
      if enableExceptionInlayHints:
        args.add("--exceptionInlayHints:on")
      else:
        args.add("--exceptionInlayHints:off")
    result.process = await startProcess(
      nimsuggestPath,
      arguments = args,
      options = {UsePath},
      stdoutHandle = AsyncProcess.Pipe,
      stderrHandle = ProcessStreamHandle(),
    )
    debug "Nimsuggest started with args", args = args
    ns.args = args
    let timeout = startupWait(nimsuggestPath, startupTimeout)
    let portLine = await result.process.stdoutStream.readLine(sep = "\n").wait(timeout)
    debug "Nimsuggest port", portLine = portLine
    ns.port =
      try:
        parseInt(portLine)
      except ValueError as exc:
        error "Failed to parse nimsuggest port", portLine = portLine
        let nextLine =
          await result.process.stdoutStream.readLine(sep = "\n").wait(timeout)
        error "Nimsuggest nextLine", nextLine = nextLine
        raise exc
    started = true
    asyncSpawn watchExit(result)
  except CancelledError as exc:
    result.errorCallback = none(ProjectCallback)
    raise exc
  except AsyncTimeoutError:
    error "Nimsuggest startup timed out", root = root
    failure = "Nimsuggest startup timed out; increase nim.nimsuggestTimeout"
  except ValueError, OSError, IOError, AsyncProcessError, AsyncStreamError:
    error "Failed to start nimsuggest", root = root, error = getCurrentExceptionMsg()
    failure = "Unable to start nimsuggest: " & getCurrentExceptionMsg()
  finally:
    if not started:
      await result.markFailed failure

proc createNimsuggest*(root: Path): Future[Project] {.gcsafe, raises: [OSError].} =
  result = createNimsuggest(
    root,
    "nimsuggest",
    "",
    proc(pr: Project) {.async: (raises: []).} =
      discard,
  )

proc toString*(bytes: openArray[byte]): string =
  result = newString(bytes.len)
  if bytes.len > 0:
    copyMem(result[0].addr, bytes[0].addr, bytes.len)

proc processQueue(self: Nimsuggest): Future[void] {.async: (raises: []).} =
  debug "processQueue", size = self.requestQueue.len
  while self.requestQueue.len != 0:
    let req = self.requestQueue.popFirst
    self.project.lastCmd = req.commandString

    logScope:
      command = req.commandString
    if req.future.finished:
      debug "Call cancelled before executed", command = req.command
    elif self.project.failed:
      debug "Nimsuggest is not working, returning empty result...", port = self.port
      req.future.complete @[]
    else:
      benchmark req.commandString:
        var res: seq[Suggest] = @[]

        var transport: StreamTransport
        try:
          let ta = initTAddress(&"127.0.0.1:{self.port}")
          transport = await ta.connect()
          discard await transport.write(req.commandString & "\c\L")

          var data = await transport.read()
          let content = data.toString()

          for lineStr in content.splitLines:
            if lineStr != "":
              case req.command
              of "known":
                let sug = Suggest()
                sug.section = ideKnown
                sug.forth = lineStr
                res.add sug
              of "inlayHints":
                res.add Suggest(inlayHintInfo: parseSuggestInlayHint(lineStr))
              else:
                let sug = parseSuggestDef(lineStr)
                if sug.isSome:
                  res.add sug.get

          if (content == ""):
            await self.project.markFailed "Server crashed/socket closed."
            debug "Server socket closed"
            if not req.future.finished:
              debug "Call cancelled before sending error", command = req.command
              req.future.fail newException(
                NimsuggestError, "Server crashed/socket closed."
              )
          if not req.future.finished:
            debug "Sending result(s)", length = res.len
            req.future.complete res
            self.successfullCall = true
            transport.close()
          else:
            debug "Call was cancelled before sending the result", command = req.command
            transport.close()
        except CancelledError, TransportError, ValueError:
          let exc = getCurrentException()
          # Fail this request and keep draining the queue: letting the error
          # escape would leave `req.future` pending and `processing` stuck.
          error "Nimsuggest call failed", command = req.command, err = exc.msg
          if transport != nil:
            transport.close()
          if not req.future.finished:
            req.future.fail (ref NimsuggestError)(msg: exc.msg, parent: exc)
  self.processing = false
  self.project.lastCmdDate = some(now())

proc call*(
    self: Nimsuggest, command, commandString: string
): Future[seq[Suggest]] {.
    async: (raw: true, raises: [CancelledError, NimsuggestError])
.} =
  result = Future[seq[Suggest]].Raising([CancelledError, NimsuggestError]).init(
      "nimsuggest.call"
    )
  self.requestQueue.addLast(
    SuggestCall(commandString: commandString, future: result, command: command)
  )
  if not self.processing:
    self.processing = true
    asyncSpawn processQueue(self)

proc call*(
    self: Nimsuggest,
    command: string,
    file: Path,
    dirtyFile: Path,
    line: int,
    column: int,
    tag = "",
): Future[seq[Suggest]] {.
    async: (raw: true, raises: [CancelledError, NimsuggestError])
.} =
  let commandString =
    if dirtyFile.string != "":
      fmt "{command} \"{file}\";\"{dirtyFile}\":{line}:{column}{tag}"
    else:
      fmt "{command} \"{file}\":{line}:{column}{tag}"
  call(self, command, commandString)

template createFullCommand(command: untyped): untyped =
  proc command*(
      self: Nimsuggest, file: Path, dirtyfile = Path(""), line: int, col: int, tag = ""
  ): Future[seq[Suggest]] {.
      async: (raw: true, raises: [CancelledError, NimsuggestError])
  .} =
    self.call(astToStr(command), file, dirtyfile, line, col, tag)

template createFileOnlyCommand(command: untyped): untyped =
  proc command*(
      self: Nimsuggest, file: Path, dirtyfile = Path("")
  ): Future[seq[Suggest]] {.
      async: (raw: true, raises: [CancelledError, NimsuggestError])
  .} =
    self.call(astToStr(command), file, dirtyfile, 0, 0)

template createGlobalCommand(command: untyped): untyped =
  proc command*(
      self: Nimsuggest
  ): Future[seq[Suggest]] {.
      async: (raw: true, raises: [CancelledError, NimsuggestError])
  .} =
    self.call(astToStr(command), Path("-"), Path(""), 0, 0)

template createRangeCommand(command: untyped) {.dirty.} =
  proc command*(
      self: Nimsuggest,
      file: Path,
      dirtyfile = Path(""),
      startLine, startCol, endLine, endCol: int,
      extra: string,
  ): Future[seq[Suggest]] {.
      async: (raw: true, raises: [CancelledError, NimsuggestError])
  .} =
    self.call(
      astToStr(command),
      file,
      dirtyfile,
      startLine,
      startCol,
      fmt ":{endLine}:{endCol}{extra}",
    )

# create commands
createFullCommand(sug)
createFullCommand(con)
createFullCommand(def)
createFullCommand(declaration)
createFullCommand(use)
createFullCommand(expand)
createFullCommand(highlight)
createFullCommand(type)
createFileOnlyCommand(chk)
createFileOnlyCommand(chkFile)
createFileOnlyCommand(changed)
createFileOnlyCommand(outline)
createFileOnlyCommand(outline2)
createFileOnlyCommand(known)
createGlobalCommand(recompile)
createRangeCommand(inlayHints)

proc globalSymbols*(
    self: Nimsuggest, query: string
): Future[seq[Suggest]] {.
    async: (raw: true, raises: [CancelledError, NimsuggestError])
.} =
  self.call("globalSymbols", fmt("globalSymbols \"{query}\""))

proc outlineFile*(
    self: Nimsuggest, file: Path, dirtyfile = Path("")
): Future[seq[Suggest]] {.
    async: (raw: true, raises: [CancelledError, NimsuggestError])
.} =
  if nsOutline2 in self.capabilities:
    self.outline2(file, dirtyfile)
  else:
    self.outline(file, dirtyfile)

proc `mod`*(
    nimsuggest: Nimsuggest, file: Path, dirtyfile = Path("")
): Future[seq[Suggest]] {.
    async: (raw: true, raises: [CancelledError, NimsuggestError])
.} =
  nimsuggest.call("ideMod", file, dirtyfile, 0, 0)

proc isKnown*(
    nimsuggest: Nimsuggest, filePath: Path
): Future[bool] {.async: (raises: [CancelledError]).} =
  let sug =
    try:
      await nimsuggest.known(filePath)
    except NimsuggestError as err:
      debug "Failed running [isKnown], assuming the file is not known",
        file = filePath, err = err.msg
      return false
  if sug.len == 0:
    return false
  debug "isKnown", filePath = filePath, sug = sug[0].forth
  return sug.len > 0 and sug[0].forth == "true"
