{.push raises: [], gcsafe.}

import
  std/[
    strformat, os, sugar, hashes, tables, strutils, sets, sequtils, setutils, times,
    files,
  ],
  with,
  chronos,
  chronos/[threadsync, asyncproc],
  chronicles,
  json_serialization,
  json_rpc/[errors, servers/socketserver],
  regex,
  stew/byteutils,
  ./protocol/[enums, types],
  ./[suggestapi, utils, nimcheck, importindex]

export RegexError

proc getVersionFromNimble(): string =
  #We should static run nimble dump instead
  const content = staticRead("nimlangserver.nimble")
  for v in content.splitLines:
    if v.startsWith("version"):
      return v.split("=")[^1].strip(chars = {' ', '"'})
  return "unknown"

const
  RESTART_COMMAND* = "nimlangserver.restart"
  RECOMPILE_COMMAND* = "nimlangserver.recompile"
  CHECK_PROJECT_COMMAND* = "nimlangserver.checkProject"
  FILE_CHECK_DELAY* = 1000
  LSPVersion* = getVersionFromNimble()
  USE_NIM_CHECK_BY_DEFAULT* = false
  NIM_EXPAND_ARC_BY_DEFAULT* = false
  NIM_EXPAND_MACRO_BY_DEFAULT* = false
  NIM_MAX_NS_PROCESSES* = 1
  NIMSUGGEST_EXTS = [".nim", ".nims", ".nimble"]
  NIM_MAX_NS_INITS* = 1

type
  NlsNimsuggestConfig* = ref object of RootObj
    projectFile*: string
    fileRegex*: string

  NlsWorkingDirectoryMaping* = ref object of RootObj
    projectFile*: string
    directory*: string

  NlsInlayTypeHintsConfig* = ref object of RootObj
    enable*: Option[bool]

  NlsInlayExceptionHintsConfig* = ref object of RootObj
    enable*: Option[bool]
    hintStringLeft*: Option[string]
    hintStringRight*: Option[string]

  NlsInlayParameterHintsConfig* = ref object of RootObj
    enable*: Option[bool]

  NlsInlayHintsConfig* = ref object of RootObj
    typeHints*: Option[NlsInlayTypeHintsConfig]
    exceptionHints*: Option[NlsInlayExceptionHintsConfig]
    parameterHints*: Option[NlsInlayParameterHintsConfig]

  NlsNotificationVerbosity* = enum
    nvNone = "none"
    nvError = "error"
    nvWarning = "warning"
    nvInfo = "info"

  NlsConfig* = ref object of RootObj
    projectMapping*: OptionalSeq[NlsNimsuggestConfig]
    workingDirectoryMapping*: OptionalSeq[NlsWorkingDirectoryMaping]
    checkOnSave*: Option[bool]
    nimsuggestPath*: Option[string]
    timeout*: Option[int]
    autoCheckFile*: Option[bool]
    autoCheckProject*: Option[bool]
    logNimsuggest*: Option[bool]
    inlayHints*: Option[NlsInlayHintsConfig]
    notificationVerbosity*: Option[NlsNotificationVerbosity]
    formatOnSave*: Option[bool]
    nimsuggestIdleTimeout*: Option[int] #idle timeout in ms
    useNimCheck*: Option[bool]
    nimExpandArc*: Option[bool]
    nimExpandMacro*: Option[bool]
    maxNimsuggestProcesses*: Option[int]
      #max number of nimsuggest processes to keep alive. zero means unlimited
    maxNimsuggestInits*: Option[int]
      #max number of nimsuggest2 processes starting at once. zero means unlimited
    nimsuggestTimeout*: Option[int]
      #timeout for the nimsuggest startup + initial compilation
    nimsuggestMaxMemory*: Option[int]
      #memory cap per nimsuggest process in MB. zero means unlimited
    maxNimsuggestBuildProcesses*: Option[int]
      #max number of parallel build jobs, nimsuggest2 only. zero means all cores
    useNimTrack*: Option[bool]

  NlsSettings* = object
    nim*: Option[NlsConfig]

  NlsFileInfo* = ref object of RootObj
    bufferText*: string
    bufferVersion*: int
    importsChanged*: bool
    publishedDiagnostics*: seq[Diagnostic]
    projectFile*: Future[Path].Raising([CancelledError, OSError, RegexError])
    changed*: bool
    fingerTable*: seq[seq[tuple[u16pos, offset: int]]]
    fileCheck*: Future[void].Raising(
      [
        CancelledError, AsyncProcessError, AsyncStreamError, OSError, IOError,
        RegexError, NimsuggestError,
      ]
    )
    edits*: uint
    path*: Path
    nimsuggestProject*: Path

  CommandLineParams* = object
    mode*: Option[ServerMode]
    transport*: Option[TransportMode]
    port*: Port #only for sockets

  ServerMode* = enum
    lsp = "lsp"
    mcp = "mcp"

  TransportMode* = enum
    stdio = "stdio"
    socket = "socket"

  PendingRequestState* = enum
    prsOnGoing = "OnGoing"
    prsCancelled = "Cancelled"
    prsComplete = "Complete"

  PendingRequest* = object
    id*: RequestId
    name*: string
    request*: FutureBase
    projectFile*: Option[string]
    startTime*: DateTime
    endTime*: DateTime
    state*: PendingRequestState

  LanguageServer* = ref object
    case serverMode*: ServerMode
    of lsp:
      lspClientCapabilities*: ClientCapabilities
      lspServerCapabilities*: ServerCapabilities
      lspInitializeParams*: InitializeParams
    of mcp:
      mcpClientCapabilities*: McpClientCapabilities
      mcpServerCapabilities*: McpServerCapabilities
      mcpInitializeParams*: McpInitializeRequestParams
    extensionCapabilities*: set[LspExtensionCapability]
    notifyAction*: NotifyAction
    callAction*: CallAction
    onExit*: OnExitCallback
    workspaceFolders*: seq[Path]
    importCatalog*: ImportCatalog
    projectFiles*: Table[Path, Project]
    nimsuggestCreations*: Table[Path, Future[void].Raising([CancelledError])]
    nimsuggestInitSlots*: AsyncSemaphore
      #Held by a nimsuggest2 while it starts, as it builds the project
    openFiles*: Table[Path, NlsFileInfo]
    workspaceConfiguration*: NlsConfig
      #What the client configured us with, or the defaults until it does.
      #Set through setWorkspaceConfiguration, read through workspaceConfigurationWait.
    workspaceConfigurationReady*: Future[void].Raising([CancelledError])
      #Completed the first time a configuration is known, and never replaced.
    inlayHintsRefreshRequest*:
      Future[JsonString].Raising([CancelledError, JsonRpcError])
    watchingFiles*: bool
    filesWithDiags*: HashSet[Path]
    lastNimsuggestProject*: Path
    nimsuggestShutdown: Future[void].Raising([])
    initialized*: bool
      #Set once initialize has run. Until then routes can't rely on its state.
    isShutdown*: bool
    storageDir*: Path
    nimblePackages*: Table[Path, NimblePackage] #nimble file to its package
    nimblePackageLoads*: Table[Path, Future[void].Raising([CancelledError])]
    testRunProcess*: Option[AsyncProcessRef]
      #There is only one test run process at a time
    srv*: RpcServer #Both modes use it to store the routes
    pendingRequests*: Table[RequestId, PendingRequest]
      #id to future. Each request is added here so we can cancel them later in the cancelRequest. Only requests, not notifications
    transportMode*: TransportMode
    served*: Future[void]
    projectErrors*: seq[ProjectError]
    lastStatusSent: JsonString
    checkInProgress*: bool
    token: uint

  Certainty* = enum
    None
    Folder
    Cfg

  NimblePackage* = object
    dir*: Path
    sourceDir*: Path
    nimDir*: Option[string]
    projectFile*: Path
    entryPoints*: seq[Path] #the project file, if any, goes first
    dumpFailed*: bool
    nimbleFileTime: Time #when the dump started

  OnExitCallback* = proc(): Future[void] {.async: (raises: []).}
    #To be called when the server is shutting down
  NotifyAction* =
    proc(name: string, params: JsonString): Future[void] {.async: (raises: []).}
    #Send a notification to the client
  CallAction* = proc(name: string, params: JsonString): Future[JsonString] {.
    async: (raises: [CancelledError, JsonRpcError])
  .} #Send a request to the client

LspJson.useDefaultReaderFor(NlsNimsuggestConfig)
LspJson.useDefaultReaderFor(NlsWorkingDirectoryMaping)
LspJson.useDefaultReaderFor(NlsInlayTypeHintsConfig)
LspJson.useDefaultReaderFor(NlsInlayExceptionHintsConfig)
LspJson.useDefaultReaderFor(NlsInlayParameterHintsConfig)
LspJson.useDefaultReaderFor(NlsInlayHintsConfig)
LspJson.useDefaultReaderFor(NlsConfig)
LspJson.useDefaultReaderFor(NlsSettings)

proc notify*[T](ls: LanguageServer, name: string, params: T) =
  if ls.serverMode != lsp:
    return
  asyncSpawn ls.notifyAction(name, JsonString LspJson.encode(params))

proc call*[T](
    ls: LanguageServer, name: string, params: T
): Future[JsonString] {.async: (raw: true, raises: [CancelledError, JsonRpcError]).} =
  ls.callAction(name, JsonString LspJson.encode(params))

func newNimsuggestInitSlots(conf: NlsConfig): AsyncSemaphore =
  let maxInits = conf.maxNimsuggestInits.get(NIM_MAX_NS_INITS)
  newAsyncSemaphore(if maxInits > 0: maxInits else: int.high)

proc initLs*(params: CommandLineParams, storageDir: string): LanguageServer =
  LanguageServer(
    workspaceConfiguration: NlsConfig(),
    nimsuggestInitSlots: newNimsuggestInitSlots(NlsConfig()),
    workspaceConfigurationReady: Future[void].Raising([CancelledError]).init("initLs"),
    filesWithDiags: initHashSet[Path](),
    serverMode: params.mode.get(),
    transportMode: params.transport.get(stdio),
    openFiles: initTable[Path, NlsFileInfo](),
    storageDir: storageDir.Path,
    extensionCapabilities: LspExtensionCapability.items.toSet,
  )

proc createProgressToken*(ls: LanguageServer): ProgressToken =
  inc ls.token
  ProgressToken(kind: ptStr, str: "token-" & $ls.token)

proc isShutdownNimsuggest*(ls: LanguageServer): bool =
  ls.nimsuggestShutdown != nil

func typeHintsEnabled*(cnf: NlsConfig): bool =
  result = true
  if cnf.inlayHints.isSome and cnf.inlayHints.get.typeHints.isSome and
      cnf.inlayHints.get.typeHints.get.enable.isSome:
    result = cnf.inlayHints.get.typeHints.get.enable.get

func exceptionHintsEnabled*(cnf: NlsConfig): bool =
  result = false
  if cnf.inlayHints.isSome and cnf.inlayHints.get.exceptionHints.isSome and
      cnf.inlayHints.get.exceptionHints.get.enable.isSome:
    result = cnf.inlayHints.get.exceptionHints.get.enable.get

func parameterHintsEnabled*(cnf: NlsConfig): bool =
  result = true
  if cnf.inlayHints.isSome and cnf.inlayHints.get.parameterHints.isSome and
      cnf.inlayHints.get.parameterHints.get.enable.isSome:
    result = cnf.inlayHints.get.parameterHints.get.enable.get

func inlayHintsEnabled*(cnf: NlsConfig): bool =
  typeHintsEnabled(cnf) or exceptionHintsEnabled(cnf) or parameterHintsEnabled(cnf)

proc supportSignatureHelp*(cc: ClientCapabilities): bool =
  let caps = cc.textDocument
  caps.isSome and caps.get.signatureHelp.isSome

proc parseSettings*(settings: LspAny): NlsConfig =
  try:
    let parsed = LspJson.decode(settings.string, Option[NlsSettings])
    parsed.get(NlsSettings()).nim.get(NlsConfig())
  except SerializationError as exc:
    debug "Failed to parse the configuration.", error = exc.msg
    NlsConfig()

proc parseWorkspaceConfiguration*(configuration: JsonString): NlsConfig =
  try:
    let items = LspJson.decode(configuration.string, seq[Option[NlsConfig]])
    if items.len > 0 and items[0].isSome:
      items[0].get
    else:
      NlsConfig()
  except SerializationError as exc:
    debug "Failed to parse the configuration.", error = exc.msg
    NlsConfig()

proc setWorkspaceConfiguration*(ls: LanguageServer, conf: NlsConfig) {.raises: [].} =
  if conf.maxNimsuggestInits != ls.workspaceConfiguration.maxNimsuggestInits:
    ls.nimsuggestInitSlots = newNimsuggestInitSlots(conf)
  ls.workspaceConfiguration = conf
  if not ls.workspaceConfigurationReady.finished:
    ls.workspaceConfigurationReady.complete()

proc workspaceConfigurationWait*(
    ls: LanguageServer
): Future[NlsConfig] {.async: (raises: [CancelledError]).} =
  if ls.workspaceConfigurationReady.finished():
    ls.workspaceConfiguration
  else:
    # only ever wait 10s for everyone
    if not await chronos.withTimeout(
      ls.workspaceConfigurationReady.join(), chronos.seconds(10)
    ):
      if not ls.workspaceConfigurationReady.finished():
        debug "Workspace config ready timeout; setting default config"
        ls.setWorkspaceConfiguration(NlsConfig())
    ls.workspaceConfiguration

proc showMessage*(
    ls: LanguageServer, message: string, typ: MessageType
) {.async: (raises: [CancelledError]).} =
  proc notify() =
    ls.notify(
      "window/showMessage", ShowMessageParams(`type`: typ.int, message: message)
    )

  let conf = await ls.workspaceConfigurationWait()
  let verbosity = conf.notificationVerbosity.get(NlsNotificationVerbosity.nvInfo)
  debug "ShowMessage ", message = message
  case verbosity
  of nvInfo:
    notify()
  of nvWarning:
    if typ.int <= MessageType.Warning.int:
      notify()
  of nvError:
    if typ == MessageType.Error:
      notify()
  else:
    discard

proc applyEdit*(
    ls: LanguageServer, params: ApplyWorkspaceEditParams
): Future[ApplyWorkspaceEditResult] {.
    async: (raises: [CancelledError, SerializationError, JsonRpcError])
.} =
  let res = await ls.call("workspace/applyEdit", params)
  LspJson.decode(res.string, ApplyWorkspaceEditResult)

proc toPendingRequestStatus(pr: PendingRequest): PendingRequestStatus =
  result.time =
    case pr.state
    of prsOnGoing:
      $(now() - pr.startTime)
    else:
      $(pr.endTime - pr.startTime)
  result.name = pr.name
  result.projectFile = pr.projectFile.get("")
  result.state = $pr.state

# https://microsoft.github.io/language-server-protocol/specifications/lsp/3.18/specification/#responseMessage
proc checkInitialized*(ls: LanguageServer) {.raises: [ApplicationError].} =
  if not ls.initialized:
    raise (ref ApplicationError)(
      code: ErrorCode.ServerNotInitialized.int, msg: "Server not initialized"
    )

proc filesServedBy(ls: LanguageServer, projectFile: Path): seq[Path] =
  for path, file in ls.openFiles:
    if file.nimsuggestProject == projectFile:
      result.add path

proc getLspStatus*(ls: LanguageServer): NimLangServerStatus {.raises: [].} =
  result.lspPath = getAppFilename()
  result.version = LSPVersion
  result.extensionCapabilities = ls.extensionCapabilities.toSeq
  for project in ls.projectFiles.values:
    let ns = project.ns
    if ns != nil:
      var nsStatus = NimsuggestStatus(
        projectFile: $project.file,
        capabilities: ns.capabilities.toSeq,
        version: ns.version,
        path: ns.nimsuggestPath,
        port: ns.port,
      )
      nsStatus.openFiles = ls.filesServedBy(project.file).mapIt($it.pathToUri)
      result.nimsuggestInstances.add nsStatus
  for path in ls.openFiles.keys:
    result.openFiles.add $path

  result.pendingRequests = ls.pendingRequests.values.toSeq.map(toPendingRequestStatus)
  result.projectErrors = ls.projectErrors

proc sendStatusChanged*(ls: LanguageServer) {.raises: [].} =
  let status = JsonString LspJson.encode(ls.getLspStatus())
  if status != ls.lastStatusSent:
    ls.notify("extension/statusUpdate", status)
    ls.lastStatusSent = status

proc requiresDynamicRegistrationForDidChangeConfiguration(ls: LanguageServer): bool =
  ls.lspClientCapabilities.workspace.isSome and
    ls.lspClientCapabilities.workspace.get.didChangeConfiguration.isSome and
    ls.lspClientCapabilities.workspace.get.didChangeConfiguration.get.dynamicRegistration.get(
      false
    )

proc supportsDynamicRegistrationForDidChangeWatchedFiles(ls: LanguageServer): bool =
  ls.lspClientCapabilities.workspace.isSome and
    ls.lspClientCapabilities.workspace.get.didChangeWatchedFiles.isSome and
    ls.lspClientCapabilities.workspace.get.didChangeWatchedFiles.get.dynamicRegistration.get(
      false
    )

proc supportsConfigurationRequest(ls: LanguageServer): bool =
  ls.lspClientCapabilities.workspace.isSome and
    ls.lspClientCapabilities.workspace.get.configuration.get(false)

proc usePullConfigurationModel*(ls: LanguageServer): bool =
  ls.requiresDynamicRegistrationForDidChangeConfiguration and
    ls.supportsConfigurationRequest

proc getNimVersion(
    nimDir: string
): Future[string] {.async: (raises: [CancelledError]).} =
  let nim = nimDir / "nim".addFileExt(ExeExt)
  let info =
    try:
      (await runProcess(nim, @["--version"])).output
    except AsyncProcessError, AsyncStreamError:
      error "Failed to get the nim version", nim = nim, error = getCurrentExceptionMsg()
      ""
  const NimCompilerVersion = "Nim Compiler Version "
  for line in info.splitLines:
    if line.startsWith(NimCompilerVersion):
      return line

proc workspaceFolderOf*(ls: LanguageServer, path: Path): Path =
  for folder in ls.workspaceFolders:
    if path.isRelTo(folder) and folder.len > result.len:
      result = folder

proc packageNimbleFile(ls: LanguageServer, file: Path): Path {.raises: [OSError].} =
  let rootPath = ls.workspaceFolderOf(file)
  let inRoot = rootPath.len > 0
  var dir = file.parentDir
  while true:
    let nimbleFiles = walkFiles((dir / "*.nimble".Path).string).toSeq
    if nimbleFiles.len == 1:
      result = nimbleFiles[0].Path
      if fileExists(dir / "nimble.paths".Path):
        return
    elif nimbleFiles.len > 1:
      debug "Ignoring a folder with several nimble files", dir = dir
    let parent = dir.parentDir
    if parent.len == 0 or parent == dir or
        (inRoot and result.len > 0 and not parent.isRelTo(rootPath)):
      return
    dir = parent

proc loadNimblePackage(
    ls: LanguageServer, nimbleFile: Path
) {.async: (raises: [CancelledError]).} =
  let packageDir = nimbleFile.parentDir
  var
    package = NimblePackage(dir: packageDir)
    name, srcDir: string
    entryPoints: seq[string]
    exitCode = -1
  debug "nimble dump starting",
    nimbleFile = nimbleFile, nimbleDir = getEnv("NIMBLE_DIR")
  var process: AsyncProcessRef
  try:
    package.nimbleFileTime = getLastModificationTime(nimbleFile.string)
    process = await startProcess(
      "nimble",
      workingDir = packageDir.string,
      arguments = @["dump"],
      options = {UsePath},
      stderrHandle = ProcessStreamHandle(), # None => chronos doesn't
      # manage stderr, child inherits ours
      stdoutHandle = AsyncProcess.Pipe,
    )
    let info = string.fromBytes(process.stdoutStream.read().await)

    for line in info.splitLines:
      if line.startsWith("srcDir"):
        srcDir = line[(1 + line.find '"') ..^ 2]
      if line.startsWith("name"):
        name = line[(1 + line.find '"') ..^ 2]
      if line.startsWith("nimDir"):
        package.nimDir = some line[(1 + line.find '"') ..^ 2]
      if line.startsWith("entryPoints"):
        entryPoints =
          line[(1 + line.find '"') ..^ 2].split(',').mapIt(it.strip(chars = {' ', '"'}))
    exitCode = await process.waitForExit()

    debug "nimble dump finished",
      nimbleFile = nimbleFile, exitCode = exitCode, nimDir = package.nimDir.get("")
  except OSError, IOError, AsyncProcessError, AsyncStreamError:
    debug "Failed to get nimble dump info",
      nimbleFile = nimbleFile, err = getCurrentExceptionMsg()
  finally:
    if process != nil:
      await shutdownChildProcess(process)

  if exitCode != 0:
    warn "nimble dump failed", nimbleFile = nimbleFile, exitCode = exitCode
    package.dumpFailed = true
    await ls.showMessage(
      fmt"nimble dump failed for {nimbleFile} (exit code {exitCode})",
      MessageType.Warning,
    )
  package.sourceDir = packageDir / srcDir.Path
  package.entryPoints =
    entryPoints.mapIt(packageDir / it.Path).filterIt(it.fileExists).deduplicate
  let projectFile = package.sourceDir / Path(name & ".nim")
  if name.len > 0 and fileExists(projectFile):
    package.projectFile = projectFile
    package.entryPoints.keepItIf(it != projectFile)
    package.entryPoints.insert(projectFile, 0)
  ls.nimblePackages[nimbleFile] = package

proc isNimbleDumpOutdated(
    ls: LanguageServer, nimbleFile: Path
): bool {.raises: [OSError].} =
  nimbleFile in ls.nimblePackages and
    getLastModificationTime(nimbleFile.string) !=
    ls.nimblePackages.getOrDefault(nimbleFile).nimbleFileTime

proc nimblePackage(
    ls: LanguageServer, file: Path
): Future[NimblePackage] {.async: (raises: [CancelledError, OSError]).} =
  if ls.isShutdownNimsuggest:
    debug "Not running nimble dump, the server is shutting down", file = file
    return NimblePackage()
  let nimbleFile = ls.packageNimbleFile(file)
  if nimbleFile.len == 0:
    return NimblePackage()
  if ls.isNimbleDumpOutdated(nimbleFile):
    ls.nimblePackages.del(nimbleFile)
    ls.nimblePackageLoads.del(nimbleFile)
  if nimbleFile notin ls.nimblePackageLoads:
    ls.nimblePackageLoads[nimbleFile] = ls.loadNimblePackage(nimbleFile)
  await ls.nimblePackageLoads.getOrDefault(nimbleFile).join()
  ls.nimblePackages.getOrDefault(nimbleFile)

proc packageNimDir(package: NimblePackage): string =
  let ret = package.nimDir.get ""
  if ret != "" and ret.dirExists: ret else: ""

proc getNimsuggestPath(
    ls: LanguageServer, conf: NlsConfig, file: Path
): Future[string] {.async: (raises: [CancelledError, OSError]).} =
  let nsPath = expandTilde(conf.nimsuggestPath.get(""))
  if nsPath != "":
    nsPath
  else:
    let package = await ls.nimblePackage(file)
    let nimDir = package.packageNimDir
    if nimDir != "":
      nimDir / "nimsuggest".addFileExt(ExeExt)
    else:
      findExe "nimsuggest"

proc getNimPath*(
    ls: LanguageServer, conf: NlsConfig, file: Path
): Future[Option[string]] {.async: (raises: [CancelledError, OSError]).} =
  let nsPath = await getNimsuggestPath(ls, conf, file)
  if nsPath != "" and nsPath.fileExists():
    some(nsPath.parentDir / "nim".addFileExt(ExeExt))
  else:
    let exe = findExe "nim"
    if exe != "":
      some(exe)
    else:
      warn "Failed to find nim path"
      none(string)

proc getProjectFileAutoGuess*(
    ls: LanguageServer, file: Path
): Future[Path] {.async: (raises: [CancelledError, OSError]).} =
  debug "Auto-guessing project file for", file = file
  result = file
  var
    path = file.splitFile.dir
    certainty = Certainty.None
    up = 0

  let conf = await ls.workspaceConfigurationWait()
  let maxNimsuggestProcesses = conf.maxNimsuggestProcesses.get(NIM_MAX_NS_PROCESSES)
  # When using only one nimsuggest process, we should not search for parent projects
  # as this will cause all files to be opened in the same nimsuggest process.
  let maxUp = if maxNimsuggestProcesses == 1: 0 else: 2
  while path.len > 0 and path != Path("/") and up < maxUp:
    let
      (dir, fname, ext) = path.splitFile()
      current = Path($fname & ext)
    if fileExists(path / current.addFileExt(".nim")) and certainty <= Folder:
      result = path / current.addFileExt(".nim")
      certainty = Folder
    if fileExists(path / current.addFileExt(".nim")) and (
      fileExists(path / current.addFileExt(".nim.cfg")) or
      fileExists(path / current.addFileExt(".nims"))
    ) and certainty <= Cfg:
      result = path / current.addFileExt(".nim")
      certainty = Cfg
    if path == dir:
      break
    path = dir
    inc up

proc getProjectFile*(
    ls: LanguageServer, file: Path
): Future[Path] {.async: (raises: [CancelledError, OSError, RegexError]).} =
  let
    rootPath = ls.workspaceFolderOf(file)
    pathRelativeToRoot =
      if rootPath.len == 0:
        none(string)
      else:
        file.tryRelativeTo(rootPath)
    conf = await ls.workspaceConfigurationWait()
    mappings = conf.projectMapping.get(@[])

  for mapping in mappings:
    var m: RegexMatch2
    if pathRelativeToRoot.isSome and
        find(pathRelativeToRoot.get(), re2(mapping.fileRegex), m):
      await ls.showMessage(
        fmt"RegEx matched `{mapping.fileRegex}` for file `{file}`", MessageType.Info
      )
      result = rootPath / mapping.projectFile.Path
      if fileExists(result):
        trace "getProjectFile?",
          project = result, file = file, matchedRegex = mapping.fileRegex
        return result
    else:
      trace "getProjectFile does not match",
        file = file, matchedRegex = mapping.fileRegex

  if file.splitFile.ext in [".nimble", ".nims"]:
    debug "NimScript file is its own project", file = file
    return file

  let package = await ls.nimblePackage(file)
  result =
    if package.projectFile.len > 0:
      debug "Found nimble project", projectFile = package.projectFile
      package.projectFile
    elif package.entryPoints.len > 0 and
      isNimsuggest2(await ls.getNimsuggestPath(conf, file)):
      debug "Found nimble entry points", projectFile = package.entryPoints[0]
      package.entryPoints[0]
    else:
      await ls.getProjectFileAutoGuess(file)

  if result.len == 0:
    result = file

  debug "getProjectFile ", project = result, file = file

proc projectFileWait*(
    file: NlsFileInfo
): Future[Path] {.async: (raises: [CancelledError, OSError, RegexError]).} =
  # Wait without allowing a cancelled request to cancel the shared future.
  # A configuration change replaces the future, so wait for the current one.
  while not file.projectFile.finished:
    await file.projectFile.join()
  try:
    file.projectFile.read()
  except FuturePendingError:
    raiseAssert "project file future remained pending after join"

proc projectFileWait*(
    ls: LanguageServer, path: Path
): Future[Path] {.async: (raises: [CancelledError, OSError, RegexError]).} =
  let file = ls.openFiles.getOrDefault(path)
  if file != nil:
    await file.projectFileWait()
  else:
    await ls.getProjectFile(path)

proc addProjectFileToPendingRequest*(
    ls: LanguageServer, id: RequestId, path: Path
) {.async: (raises: []).} =
  try:
    if id in ls.pendingRequests:
      var projectFile = path
      if projectFile notin ls.projectFiles:
        if path in ls.openFiles:
          projectFile = await ls.openFiles[path].projectFileWait()

      ls.pendingRequests[id].projectFile = some $projectFile
      ls.sendStatusChanged
  except CancelledError:
    discard
  except KeyError, OSError, RegexError:
    error "addProjectFileToPendingRequest failed",
      path = path, msg = getCurrentExceptionMsg()

proc getWorkingDir*(
    ls: LanguageServer, file: Path
): Future[Path] {.async: (raises: [CancelledError, OSError]).} =
  let
    rootPath = ls.workspaceFolderOf(file)
    pathRelativeToRoot =
      if rootPath.len == 0:
        none(string)
      else:
        file.tryRelativeTo(rootPath)
    conf = await ls.workspaceConfigurationWait()
    mapping = conf.workingDirectoryMapping.get(@[])

  for m in mapping:
    if pathRelativeToRoot.isSome and m.projectFile == pathRelativeToRoot.get():
      return rootPath / m.directory.Path

  let package = await ls.nimblePackage(file)
  if package.dir.len > 0:
    package.dir
  elif rootPath.len > 0:
    rootPath
  else:
    file.parentDir

proc progressSupported(ls: LanguageServer): bool =
  ls.serverMode == lsp and
    ls.lspInitializeParams.capabilities.window
    .get(WindowClientCapabilities()).workDoneProgress
    .get(false)

proc progress*[T](ls: LanguageServer, token: ProgressToken, value: T) =
  if ls.progressSupported:
    ls.notify("$/progress", ProgressParams[T](token: token, value: value))

proc progressBegin*(ls: LanguageServer, token: ProgressToken, title: string) =
  ls.progress(token, WorkDoneProgressBegin(kind: "begin", title: title))

proc progressEnd*(ls: LanguageServer, token: ProgressToken) =
  ls.progress(token, WorkDoneProgressEnd(kind: "end"))

proc workDoneProgressCreate*(ls: LanguageServer, token: ProgressToken) =
  if ls.progressSupported:
    discard ls.call(
      "window/workDoneProgress/create", WorkDoneProgressCreateParams(token: token)
    )

proc progressBegin*(ls: LanguageServer, title: string): ProgressToken =
  result = ls.createProgressToken()
  ls.workDoneProgressCreate(result)
  ls.progressBegin(result, title)

proc cancelPendingFileChecks*(ls: LanguageServer, nimsuggest: Nimsuggest) =
  # stop all checks on file level if we are going to run checks on project
  # level.
  for path in ls.filesServedBy(nimsuggest.project.file):
    let info = ls.openFiles.getOrDefault(path)
    if info != nil and info.fileCheck != nil and not info.fileCheck.finished():
      info.fileCheck.cancelSoon()

proc pathStorageLocation*(ls: LanguageServer, path: Path): Path =
  ls.storageDir / Path(hash(path).toHex & ".nim")

proc pathToStash*(ls: LanguageServer, path: Path): Path =
  let file = ls.openFiles.getOrDefault(path)
  if file != nil and file.changed:
    pathStorageLocation(ls, path)
  else:
    Path("")

proc toUtf16Pos*(ls: LanguageServer, path: Path, line: int, utf8Pos: int): Option[int] =
  let file = ls.openFiles.getOrDefault(path)
  if file != nil and line in 0 ..< file.fingerTable.len:
    let utf16Pos = file.fingerTable[line].utf8to16(utf8Pos)
    return some(utf16Pos)
  else:
    return none(int)

proc toUtf16Pos*(suggest: Suggest, ls: LanguageServer): Suggest =
  result = suggest
  let pos = toUtf16Pos(ls, suggest.filePath, suggest.line - 1, suggest.column)
  if pos.isSome:
    result.column = pos.get()

proc toUtf16Pos*(
    suggest: SuggestInlayHint, ls: LanguageServer, path: Path
): SuggestInlayHint =
  result = suggest
  let pos = toUtf16Pos(ls, path, suggest.line - 1, suggest.column)
  if pos.isSome:
    result.column = pos.get()

proc toUtf16Pos*(checkResult: CheckResult, ls: LanguageServer): CheckResult =
  result = checkResult
  let path = checkResult.file
  let pos = toUtf16Pos(ls, path, checkResult.line - 1, checkResult.column)
  if pos.isSome:
    result.column = pos.get()

  for i in 0 ..< result.stacktrace.len:
    let stPos =
      toUtf16Pos(ls, path, result.stacktrace[i].line - 1, result.stacktrace[i].column)
    if stPos.isSome:
      result.stacktrace[i].column = stPos.get()

proc range*(startLine, startCharacter, endLine, endCharacter: int): Range =
  Range(
    start: Position(line: uinteger(startLine), character: uinteger(startCharacter)),
    `end`: Position(line: uinteger(endLine), character: uinteger(endCharacter)),
  )

proc toLabelRange*(suggest: Suggest): Range =
  with suggest:
    range(line - 1, column, line - 1, column + utf16Len(qualifiedPath[^1]))

proc toDiagnostic(suggest: Suggest): Diagnostic =
  with suggest:
    let
      textStart = doc.find('\'')
      textEnd = doc.rfind('\'')
      endColumn =
        if textStart >= 0 and textEnd > textStart:
          column + utf16Len(doc[textStart + 1 ..< textEnd])
        else:
          column + 1

    Diagnostic(
      `range`: range(line - 1, column, line - 1, endColumn),
      severity: some(
        case forth
        of "Error": DiagnosticSeverity.Error.int
        of "Hint": DiagnosticSeverity.Hint.int
        of "Warning": DiagnosticSeverity.Warning.int
        else: DiagnosticSeverity.Error.int
      ),
      message: DiagnosticMessage(kind: dmStr, str: doc),
      source: some "nim",
    )

proc toDiagnostic(checkResult: CheckResult): Diagnostic =
  let
    textStart = checkResult.msg.find('\'')
    textEnd = checkResult.msg.rfind('\'')
    endColumn =
      if textStart >= 0 and textEnd >= 0 and textEnd > textStart:
        checkResult.column + utf16Len(checkResult.msg[textStart + 1 ..< textEnd])
      else:
        checkResult.column + 1

  Diagnostic(
    `range`: range(
      checkResult.line - 1,
      max(0, checkResult.column),
      checkResult.line - 1,
      max(0, endColumn),
    ),
    severity: some(
      case checkResult.severity
      of "Error": DiagnosticSeverity.Error.int
      of "Hint": DiagnosticSeverity.Hint.int
      of "Warning": DiagnosticSeverity.Warning.int
      else: DiagnosticSeverity.Error.int
    ),
    message: DiagnosticMessage(kind: dmStr, str: checkResult.msg),
    source: some "nim",
  )

proc sendDiagnostics*(
    ls: LanguageServer, diagnostics: seq[Suggest] | seq[CheckResult], path: Path
) =
  trace "Sending diagnostics", count = diagnostics.len, path = path
  let params = PublishDiagnosticsParams(
    uri: pathToUri(path),
    diagnostics: diagnostics.map(x => x.toUtf16Pos(ls).toDiagnostic),
  )
  let info = ls.openFiles.getOrDefault(path)
  if info != nil:
    info.publishedDiagnostics = params.diagnostics
  ls.notify("textDocument/publishDiagnostics", params)
  if diagnostics.len != 0:
    ls.filesWithDiags.incl path
  else:
    ls.filesWithDiags.excl path

proc createOrRestartNimsuggest*(
  ls: LanguageServer, projectFile: Path, path = Path("")
): Future[void] {.async: (raw: true, raises: [CancelledError]).}

proc isLiveNimsuggestProject(ls: LanguageServer, projectFile: Path): bool =
  projectFile in ls.projectFiles or projectFile in ls.nimsuggestCreations

proc liveNimsuggestProjects*(ls: LanguageServer): seq[Path] =
  ## Running + starting instances.
  for projectFile, project in ls.projectFiles:
    if not project.failed:
      result.add projectFile
  for projectFile in ls.nimsuggestCreations.keys:
    if projectFile notin result:
      result.add projectFile

proc canSpawnNimsuggest(ls: LanguageServer, conf: NlsConfig): bool =
  let nsCount = ls.liveNimsuggestProjects.len
  let maxNimsuggestProcesses = conf.maxNimsuggestProcesses.get(NIM_MAX_NS_PROCESSES)
  result = maxNimsuggestProcesses == 0 or nsCount < maxNimsuggestProcesses
  debug "canSpawnNimsuggest",
    result = result, nsCount = nsCount, maxNimsuggestProcesses = maxNimsuggestProcesses

proc reuseLastNimsuggestProject(
    ls: LanguageServer, path: Path
): Future[Path] {.async: (raises: [CancelledError]).} =
  let project = ls.projectFiles.getOrDefault(ls.lastNimsuggestProject)
  if project == nil or project.failed:
    return Path("")
  let isKnown = await project.ns.isKnown(path)
  if isKnown and project.file in ls.projectFiles:
    debug "Reached the maximum instances of nimsuggest, reusing the last used instance",
      path = path, project = project.file
    project.file
  else:
    debug "Reached the maximum instances of nimsuggest, the last used instance does not know the file",
      path = path, project = project.file
    Path("")

proc isFailedNimsuggest(ls: LanguageServer, projectFile: Path): bool =
  let project = ls.projectFiles.getOrDefault(projectFile)
  project != nil and project.failed

proc hasServingNimsuggest(ls: LanguageServer, file: NlsFileInfo): bool =
  file.nimsuggestProject.len > 0 and ls.isLiveNimsuggestProject(file.nimsuggestProject) and
    not ls.isFailedNimsuggest(file.nimsuggestProject)

proc modificationTime(path: Path): Time =
  try:
    getLastModificationTime(path.string)
  except OSError:
    Time()

proc readNimblePaths(path: Path): string =
  try:
    readFile(path.string)
  except IOError:
    ""

proc stopIfPackageChanged(
    ls: LanguageServer, projectFile: Path
): Future[bool] {.async: (raises: []).} =
  let project = ls.projectFiles.getOrDefault(projectFile)
  if project == nil or project.nimblePaths.len == 0:
    return false
  let time = modificationTime(project.nimblePaths)
  if time == project.nimblePathsTime:
    return false
  if readNimblePaths(project.nimblePaths) == project.nimblePathsContent:
    project.nimblePathsTime = time
    return false
  debug "nimble.paths changed, stopping nimsuggest", projectFile = projectFile
  for path in ls.filesServedBy(projectFile):
    let file = ls.openFiles.getOrDefault(path)
    file.projectFile = ls.getProjectFile(path)
    file.nimsuggestProject = Path("")
  await project.stopWait()
  if ls.projectFiles.getOrDefault(projectFile) == project:
    ls.projectFiles.del(projectFile)
  true

proc servingNimsuggestProject(
    ls: LanguageServer, path: Path
): Future[Path] {.async: (raises: [CancelledError, OSError, RegexError]).} =
  let file = ls.openFiles.getOrDefault(path)
  if file != nil and ls.hasServingNimsuggest(file):
    file.nimsuggestProject
  else:
    await ls.projectFileWait(path)

proc getNimsuggestInner(
    ls: LanguageServer, path: Path
): Future[Nimsuggest] {.async: (raises: [CancelledError, OSError, RegexError]).} =
  var nsProject = await ls.servingNimsuggestProject(path)
  if await ls.stopIfPackageChanged(nsProject):
    nsProject = await ls.servingNimsuggestProject(path)
  let conf = await ls.workspaceConfigurationWait()
  if not ls.isLiveNimsuggestProject(nsProject) and not ls.canSpawnNimsuggest(conf):
    nsProject = await ls.reuseLastNimsuggestProject(path)
  let file = ls.openFiles.getOrDefault(path)
  if file != nil:
    file.nimsuggestProject = nsProject
  if nsProject.len == 0:
    return nil
  let running = ls.projectFiles.getOrDefault(nsProject)
  if running == nil or (running.isStopping and not running.failed):
    debug "Creating new nimsuggest instance", path = path, projectFile = nsProject
    await ls.createOrRestartNimsuggest(nsProject, path)
  let project = ls.projectFiles.getOrDefault(nsProject)
  if project == nil or project.failed:
    debug "Failed to get nimsuggest", path = path, projectFile = nsProject
    return nil
  ls.lastNimsuggestProject = nsProject
  project.ns

proc checkNimsuggestProject(
    ls: LanguageServer, path: Path, nimsuggest: Nimsuggest
): Future[void] {.
    async: (
      raises: [
        CancelledError, AsyncProcessError, AsyncStreamError, OSError, IOError,
        RegexError, NimsuggestError,
      ]
    )
.} =
  if nimsuggest.checkProjectInProgress:
    debug "Check project is already running", path = path
    nimsuggest.needsCheckProject = true
    return

  ls.cancelPendingFileChecks(nimsuggest)

  let token = ls.progressBegin(fmt "Checking project {path}")
  nimsuggest.checkProjectInProgress = true
  defer:
    nimsuggest.checkProjectInProgress = false
    ls.progressEnd(token)

  proc getFilepath(s: Suggest): Path =
    s.filePath

  nimsuggest.stale = false
  let
    diagnostics = nimsuggest.chk(path, ls.pathToStash(path)).await().filter(
        sug => sug.filePath.string != "???"
      )
    filesWithDiags = diagnostics.map(s => s.filePath).toHashSet

  debug "Found diagnostics", file = filesWithDiags
  if not nimsuggest.stale and not nimsuggest.needsCheckProject:
    for (file, diags) in groupBy(diagnostics, getFilepath):
      ls.sendDiagnostics(diags, file)

    # clean files with no diags
    for file in ls.filesWithDiags:
      if not filesWithDiags.contains file:
        debug "Sending zero diags", path = file
        let params = PublishDiagnosticsParams(
          uri: pathToUri(file), diagnostics: newSeq[Diagnostic]()
        )
        ls.notify("textDocument/publishDiagnostics", params)
    ls.filesWithDiags = filesWithDiags

  if nimsuggest.needsCheckProject:
    nimsuggest.needsCheckProject = false
    callSoon do(data: pointer) {.gcsafe.}:
      debug "Running delayed check project...", path = path
      traceAsyncErrors ls.checkNimsuggestProject(path, nimsuggest)

proc getNimsuggest*(
    ls: LanguageServer, path: Path
): Future[Option[Nimsuggest]] {.
    async: (raises: [CancelledError, OSError, IOError, RegexError])
.} =
  let ns = await getNimsuggestInner(ls, path)
  if ns == nil:
    debug "Nimsuggest not found", path = path
    return none(Nimsuggest)
  if ns.stale and not ns.checkProjectInProgress:
    ns.stale = false
    traceAsyncErrors ls.checkNimsuggestProject(path, ns)
  some ns

proc tryGetNimsuggest*(
    ls: LanguageServer, path: Path
): Future[Option[Nimsuggest]] {.
    async: (raises: [CancelledError, OSError, IOError, RegexError])
.} =
  if path notin ls.openFiles:
    return none(Nimsuggest)
  await ls.getNimsuggest(path)

proc didOpenFile*(
    ls: LanguageServer, path: Path, text: string, version = 0
): Future[void] {.async: (raises: [CancelledError, OSError, IOError, RegexError]).} =
  if path.splitFile.ext notin NIMSUGGEST_EXTS:
    debug "Ignoring a document nimsuggest can't handle", path = path
    return
  debug "New document opened:", path = path
  let file = open(ls.pathStorageLocation(path).string, fmWrite)
  let projectFileFuture = ls.getProjectFile(path)
  let openFile = NlsFileInfo(
    bufferText: text,
    bufferVersion: version,
    projectFile: projectFileFuture,
    changed: false,
    fingerTable: @[],
    path: path,
  )
  ls.openFiles[path] = openFile

  try:
    for line in text.splitLines:
      openFile.fingerTable.add line.createUTFMapping()
      file.writeLine line
  finally:
    file.close()

  let projectFile = await openFile.projectFileWait()
  debug "Document associated with the following projectFile",
    path = path, projectFile = projectFile
  await ls.showMessage(fmt "Opening {path}", MessageType.Info)

proc checkProject*(
    ls: LanguageServer, path: Path
): Future[void] {.
    async: (
      raises: [
        CancelledError, AsyncProcessError, AsyncStreamError, OSError, IOError,
        RegexError, NimsuggestError,
      ]
    )
.} =
  if ls.checkInProgress:
    return
  ls.checkInProgress = true
  defer:
    ls.checkInProgress = false

  let conf = await ls.workspaceConfigurationWait()
  if not conf.autoCheckProject.get(true):
    return
  if path.len == 0:
    warn "Checking project with empty path"
    return

  if conf.useNimCheck.get(USE_NIM_CHECK_BY_DEFAULT):
    let nimPath = await ls.getNimPath(conf, path)
    if nimPath.isNone:
      return

    proc getFilePath(c: CheckResult): Path =
      c.file

    let token = ls.progressBegin(fmt "Checking project {path}")
    defer:
      ls.progressEnd(token)
    let diagnostics = await nimCheck(path, nimPath.get)
    let filesWithDiags = diagnostics.map(r => r.file).toHashSet

    debug "Found diagnostics", file = filesWithDiags
    for (file, diags) in groupBy(diagnostics, getFilePath):
      ls.sendDiagnostics(diags, file)

    # clean files with no diags
    for file in ls.filesWithDiags:
      if not filesWithDiags.contains file:
        debug "Sending zero diags", path = file
        let params = PublishDiagnosticsParams(
          uri: pathToUri(file), diagnostics: newSeq[Diagnostic]()
        )
        ls.notify("textDocument/publishDiagnostics", params)
    ls.filesWithDiags = filesWithDiags
    return

  debug "Running diagnostics", path = path
  let ns = await ls.getNimsuggest(path)
  if ns.isNone:
    return
  await ls.checkNimsuggestProject(path, ns.get)

proc onErrorCallback(
    ls: LanguageServer, project: Project
): Future[void] {.async: (raises: []).} =
  warn "Server stopped.", projectFile = project.file
  try:
    await ls.showMessage(
      fmt "Server failed with {project.errorMessage}.", MessageType.Error
    )
  except CancelledError:
    let ex = getCurrentException()
    error "An error has ocurred while handling nimsuggest err", msg = ex.msg
    writeStackTrace(ex)
  finally:
    if project.file.len > 0:
      ls.projectErrors.add ProjectError(
        projectFile: $project.file,
        errorMessage: project.errorMessage,
        lastKnownCmd: project.lastCmd,
      )
      ls.sendStatusChanged()

func initSlots(ls: LanguageServer, nimsuggestPath: string): AsyncSemaphore =
  if isNimsuggest2(nimsuggestPath):
    ls.nimsuggestInitSlots
  else:
    newAsyncSemaphore(int.high)

template withSlot(slots: AsyncSemaphore, body: untyped): untyped =
  let semaphore = slots
  await semaphore.acquire()
  try:
    body
  finally:
    semaphore.release2()

proc createOrRestartNimsuggestImpl(
    ls: LanguageServer, projectFile: Path, path: Path
): Future[void] {.async: (raises: [CancelledError]).} =
  let running = ls.projectFiles.getOrDefault(projectFile)
  if running != nil:
    ls.projectFiles.del(projectFile)
    running.errorCallback = none(ProjectCallback)
    await running.stopWait()
  let nimbleFile =
    try:
      ls.packageNimbleFile(projectFile)
    except OSError:
      default(Path)
  let nimblePaths =
    if nimbleFile.len > 0:
      nimbleFile.parentDir / "nimble.paths".Path
    else:
      default(Path)
  let nimblePathsTime = modificationTime(nimblePaths)
  let nimblePathsContent =
    if nimblePaths.len > 0:
      readNimblePaths(nimblePaths)
    else:
      ""
  let projectNext =
    try:
      debug "Starting createOrRestartNimsuggest", projectFile = projectFile, path = path
      let
        configuration = await ls.workspaceConfigurationWait()
        workingDir = await ls.getWorkingDir(projectFile)
        nimsuggestPath = await ls.getNimsuggestPath(configuration, projectFile)
        version = await getNimVersion(nimsuggestPath.parentDir)
        errorCallback = partial(onErrorCallback, ls)
        package = await ls.nimblePackage(projectFile)
        otherProjects =
          if projectFile in package.entryPoints:
            package.entryPoints
          else:
            @[]

      debug "Creating new nimsuggest project",
        projectFile = projectFile, nimVersion = version, nimsuggestPath = nimsuggestPath

      withSlot(ls.initSlots(nimsuggestPath)):
        let token =
          ls.progressBegin(fmt "Starting nimsuggest for {projectFile.extractFilename}")
        defer:
          ls.progressEnd(token)
        await createNimsuggest(
          projectFile,
          nimsuggestPath,
          version,
          errorCallback,
          workingDir,
          configuration.logNimsuggest.get(false),
          configuration.exceptionHintsEnabled,
          configuration.nimsuggestMaxMemory,
          configuration.nimsuggestTimeout.get(NIMSUGGEST_STARTUP_TIMEOUT),
          otherProjects,
          configuration.maxNimsuggestBuildProcesses,
        )
    except CancelledError as exc:
      debug "Create/restart nimsuggest cancelled", projectFile = projectFile
      raise exc
    except OSError, IOError:
      error "Failed to create/restart nimsuggest",
        projectFile = projectFile, error = getCurrentExceptionMsg()
      let failed = failedProject(
        projectFile, "Unable to start nimsuggest: " & getCurrentExceptionMsg()
      )
      await ls.onErrorCallback(failed)
      failed

  projectNext.nimblePaths = nimblePaths
  projectNext.nimblePathsTime = nimblePathsTime
  projectNext.nimblePathsContent = nimblePathsContent
  ls.projectFiles[projectFile] = projectNext
  ls.sendStatusChanged()
  if not projectNext.failed:
    debug "Nimsuggest initialized successfully", projectFile = projectFile
    traceAsyncErrors ls.checkProject(path)
    await ls.showMessage(
      fmt "Nimsuggest initialized for {projectFile}", MessageType.Info
    )

proc createOrRestartNimsuggestUnprotected(
    ls: LanguageServer, projectFile: Path, path: Path
): Future[void] {.async: (raises: [CancelledError]).} =
  if ls.isShutdownNimsuggest:
    debug "Not starting nimsuggest, the server is shutting down",
      projectFile = projectFile
    return
  let inFlight = ls.nimsuggestCreations.getOrDefault(projectFile)
  if not inFlight.isNil and not inFlight.finished:
    await inFlight
  else:
    let creation = ls.createOrRestartNimsuggestImpl(projectFile, path)
    ls.nimsuggestCreations[projectFile] = creation
    try:
      await creation
    finally:
      if ls.nimsuggestCreations.getOrDefault(projectFile) == creation:
        ls.nimsuggestCreations.del(projectFile)

proc createOrRestartNimsuggest*(
    ls: LanguageServer, projectFile: Path, path = Path("")
): Future[void] {.async: (raw: true, raises: [CancelledError]).} =
  ls.createOrRestartNimsuggestUnprotected(projectFile, path).join()

proc stopNimsuggests*(ls: LanguageServer) {.async: (raises: []).} =
  debug "Stopping all nimsuggest instances"
  let
    creations = toSeq(ls.nimsuggestCreations.values)
    projects = toSeq(ls.projectFiles.values)
  var stops: seq[Future[void].Raising([])]
  for creation in creations:
    stops.add creation.cancelAndWait()
  for project in projects:
    project.errorCallback = none(ProjectCallback)
    stops.add project.stopWait()
  await noCancel allFutures(stops)
  for project in projects:
    if ls.projectFiles.getOrDefault(project.file) == project:
      ls.projectFiles.del(project.file)

proc maybeRegisterCapabilityDidChangeConfiguration*(
    ls: LanguageServer
) {.async: (raises: [CancelledError]).} =
  if ls.requiresDynamicRegistrationForDidChangeConfiguration:
    let registrationParams = RegistrationParams(
      registrations: @[
        Registration(
          id: "a4606617-82c1-4e22-83db-0095fecb1093",
          `method`: "workspace/didChangeConfiguration",
        )
      ]
    )
    try:
      let res = await ls.call("client/registerCapability", registrationParams)
      debug "Got response for the didChangeConfiguration registration:",
        res = res.string
    except JsonRpcError as err:
      warn "The didChangeConfiguration registration failed", err = err.msg

proc maybeRegisterCapabilityDidChangeWatchedFiles*(
    ls: LanguageServer
) {.async: (raises: [CancelledError]).} =
  if ls.supportsDynamicRegistrationForDidChangeWatchedFiles:
    let watchers = @[
      FileSystemWatcher(
        globPattern: GlobPattern(kind: gpPattern, pattern: "**/*.nim"),
        kind: some(WatchKind.Create.int or WatchKind.Change.int or WatchKind.Delete.int),
      )
    ]
    let reg = Registration(
      id: "workspace-did-change-watched-files",
      `method`: "workspace/didChangeWatchedFiles",
      registerOptions: some JsonString(
        LspJson.encode(DidChangeWatchedFilesRegistrationOptions(watchers: watchers))
      ),
    )
    let regParams = RegistrationParams(registrations: @[reg])
    try:
      let res = await ls.call("client/registerCapability", regParams)
      debug "Got response for the didChangeWatchedFiles registration:", res = res.string
      ls.watchingFiles = true
    except JsonRpcError as err:
      warn "The didChangeWatchedFiles registration failed", err = err.msg

proc markNimsuggestsStale*(ls: LanguageServer) =
  for project in ls.projectFiles.values:
    if project.ns != nil:
      project.ns.stale = true

proc handleConfigurationChanges*(
    ls: LanguageServer, oldConfiguration, newConfiguration: NlsConfig
): Future[void] {.async: (raises: [CancelledError]).} =
  if $(%oldConfiguration) == $(%newConfiguration):
    return
  let stopping = ls.stopNimsuggests()
  defer:
    await stopping
  for path, file in ls.openFiles:
    file.projectFile = ls.getProjectFile(path)
    file.nimsuggestProject = Path("")
  ls.sendStatusChanged()
  if ls.lspClientCapabilities.workspace.isSome and
      ls.lspClientCapabilities.workspace.get.inlayHint.isSome and
      ls.lspClientCapabilities.workspace.get.inlayHint.get.refreshSupport.get(false):
    debug "Sending inlayHint refresh"
    #An empty object means no params at all
    ls.inlayHintsRefreshRequest = ls.call("workspace/inlayHint/refresh", JsonString"{}")

proc maybeRequestConfigurationFromClient*(
    ls: LanguageServer
): Future[void] {.async: (raises: []).} =
  if ls.supportsConfigurationRequest:
    debug "Requesting configuration from the client"
    try:
      let configurationParams =
        ConfigurationParams(items: @[ConfigurationItem(section: some "nim")])
      let configuration = await ls.call("workspace/configuration", configurationParams)
      debug "Received the following configuration", configuration = configuration.string
      #the first configuration is not a change, so there is nothing to handle
      let
        hadConfiguration = ls.workspaceConfigurationReady.finished
        oldConfiguration = ls.workspaceConfiguration
      ls.setWorkspaceConfiguration(parseWorkspaceConfiguration(configuration))
      if hadConfiguration:
        await ls.handleConfigurationChanges(oldConfiguration, ls.workspaceConfiguration)
    except CancelledError:
      error "Failed to handle the client configuration",
        error = getCurrentExceptionMsg()
    except JsonRpcError as exc:
      error "Failed to request the client configuration", error = exc.msg
      if not ls.workspaceConfigurationReady.finished():
        ls.setWorkspaceConfiguration(NlsConfig())
  else:
    debug "Client does not support workspace/configuration"
    if not ls.workspaceConfigurationReady.finished():
      ls.setWorkspaceConfiguration(NlsConfig())

proc getCharacter*(
    ls: LanguageServer, path: Path, line: int, character: int
): Option[int] =
  let info = ls.openFiles.getOrDefault(path)
  if info != nil and line in 0 ..< info.fingerTable.len:
    some info.fingerTable[line].utf16to8(character)
  else:
    none(int)

proc shutdownNimsuggestImpl(ls: LanguageServer) {.async: (raises: []).} =
  debug "stopping child nimsuggest processes"
  var shutdowns: seq[Future[void].Raising([])]
  for load in ls.nimblePackageLoads.values:
    shutdowns.add load.cancelAndWait()
  shutdowns.add ls.stopNimsuggests()
  await noCancel allFutures(shutdowns)

proc shutdownNimsuggest*(ls: LanguageServer) {.async: (raises: []).} =
  if ls.nimsuggestShutdown == nil:
    ls.nimsuggestShutdown = ls.shutdownNimsuggestImpl()
  await noCancel ls.nimsuggestShutdown

proc checkFile*(
    ls: LanguageServer, file: NlsFileInfo
): Future[void] {.
    async: (
      raises: [
        CancelledError, AsyncProcessError, AsyncStreamError, OSError, IOError,
        RegexError, NimsuggestError,
      ]
    )
.} =
  let path = file.path
  let edits = file.edits
  let conf = await ls.workspaceConfigurationWait()
  let token = ls.progressBegin(fmt "Checking {path}")
  defer:
    ls.progressEnd(token)

  if conf.useNimCheck.get(USE_NIM_CHECK_BY_DEFAULT):
    let nimPath = await ls.getNimPath(conf, path)
    if nimPath.isNone:
      return
    let checkResults = await nimCheck(path, nimPath.get)
    if file.edits == edits:
      ls.sendDiagnostics(checkResults, path)
    return

  let closed = path notin ls.openFiles
  let ns =
    if closed:
      let project = ls.projectFiles.getOrDefault(file.nimsuggestProject)
      if project != nil and not project.failed:
        some project.ns
      else:
        none(Nimsuggest)
    else:
      await ls.tryGetNimsuggest(path)
  let dirtyFile =
    if closed:
      path
    elif edits > 0:
      # Undo can restore the bytes on disk. A path-only chkFile can then reuse
      # the previous dirty buffer's diagnostics. didChange also stashes undo.
      ls.pathStorageLocation(path)
    else:
      ls.pathToStash(path)
  if ns.isSome:
    let diagnostics = await ns.get().chkFile(path, dirtyFile)
    if file.edits == edits:
      file.importsChanged = false
      ls.sendDiagnostics(diagnostics, path)

proc didCloseFile*(
    ls: LanguageServer, path: Path
): Future[void] {.async: (raises: []).} =
  debug "Closed the following document:", path = path

  let file = ls.openFiles.getOrDefault(path)
  ls.openFiles.del path

  if file != nil and file.changed:
    # check the file if it is closed but not saved.
    traceAsyncErrors ls.checkFile(file)

proc removeCompletedPendingRequests(
    ls: LanguageServer, maxTimeAfterRequestWasCompleted = initDuration(seconds = 10)
) =
  var toRemove = newSeq[RequestId]()
  for id, pr in ls.pendingRequests:
    if pr.state != prsOnGoing:
      let passedTime = now() - pr.endTime
      if passedTime > maxTimeAfterRequestWasCompleted:
        toRemove.add id

  for id in toRemove:
    ls.pendingRequests.del id

proc removeIdleNimsuggests*(ls: LanguageServer) {.async: (raises: [CancelledError]).} =
  if ls.projectFiles.len == 0:
    return
  const DefaultNimsuggestIdleTimeout = 120000
  let conf = await ls.workspaceConfigurationWait()
  let timeout = conf.nimsuggestIdleTimeout.get(DefaultNimsuggestIdleTimeout)
  var toStop = newSeq[Project]()
  for project in ls.projectFiles.values:
    if project.failed or ls.filesServedBy(project.file).len > 0:
      continue
    if project.lastCmdDate.isSome:
      let passedTime = now() - project.lastCmdDate.get()
      if passedTime.inMilliseconds > timeout:
        toStop.add(project)

  for project in toStop:
    debug "Removing idle nimsuggest", project = project.file
    project.errorCallback = none(ProjectCallback)
    await project.stopWait()
    if ls.projectFiles.getOrDefault(project.file) == project:
      ls.projectFiles.del(project.file)

    await ls.showMessage(
      fmt"Nimsuggest for {project.file} was stopped because it was idle for too long",
      MessageType.Info,
    )

proc tick*(ls: LanguageServer): Future[void] {.async: (raises: []).} =
  # debug "Ticking at ", now = now(), prs = ls.pendingRequests.len
  try:
    ls.removeCompletedPendingRequests()
    await ls.removeIdleNimsuggests()
    ls.sendStatusChanged
  except CancelledError:
    let ex = getCurrentException()
    error "Error in tick", msg = ex.msg
    writeStackTrace(ex)
