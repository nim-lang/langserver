{.push raises: [], gcsafe.}

import
  std/[
    os, sugar, sequtils, tables, strformat, strscans, times, json, parseutils, strutils,
    files,
  ],
  with,
  chronos,
  chronos/asyncproc,
  chronicles,
  json_rpc/[errors, server],
  json_serialization,
  regex,
  stew/byteutils,
  ../[testrunner, nimexpand, suggestapi, trackapi, ls, utils, importactions, importindex],
  ../protocol/[enums, types]

import macros except error

export RegexError

proc getNphPath(): Option[string] {.raises: [OSError].} =
  let path = findExe "nph"
  if path == "":
    none(string)
  else:
    some path

proc getWorkspaceFolders(ip: InitializeParams): seq[Path] {.raises: [UriParseError].} =
  if ip.workspaceFolders.isSome:
    for folder in ip.workspaceFolders.get:
      result.add folder.uri.uriToPath
  elif ip.rootUri.isSome:
    result.add ip.rootUri.get.uriToPath
  elif ip.rootPath.get("") != "":
    result.add ip.rootPath.get.Path

# Routes

# https://microsoft.github.io/language-server-protocol/specifications/lsp/3.18/specification/#initialize
proc initialize*(
    p: tuple[ls: LanguageServer, onExit: OnExitCallback], params: InitializeParams
): Future[InitializeResult] {.async: (raises: [OSError, UriParseError]).} =
  debug "Initialize received..."
  p.ls.lspInitializeParams = params
  p.ls.workspaceFolders = params.getWorkspaceFolders()
  p.ls.lspClientCapabilities = params.capabilities
  result = InitializeResult(
    capabilities: ServerCapabilities(
      textDocumentSync: some ServerCapabilitiesTextDocumentSync(
        kind: stdsOptions,
        options: TextDocumentSyncOptions(
          openClose: some(true),
          change: some(TextDocumentSyncKind.Full.int),
          willSave: some(false),
          willSaveWaitUntil: some(true),
          save: some TextDocumentSyncOptionsSave(
            kind: tdsosOptions, options: SaveOptions(includeText: some(true))
          ),
        ),
      ),
      hoverProvider: some(true),
      workspace: some(
        WorkspaceOptions(
          workspaceFolders: some(
            WorkspaceFoldersServerCapabilities(
              supported: some(true),
              changeNotifications:
                some WorkspaceFoldersChangeNotifications(kind: wfcnBool, boolean: true),
            )
          )
        )
      ),
      completionProvider: some CompletionOptions(
        triggerCharacters: some(@["."]), resolveProvider: some(false)
      ),
      signatureHelpProvider:
        some SignatureHelpOptions(triggerCharacters: some(@["(", ","])),
      definitionProvider: some(true),
      declarationProvider: some(true),
      typeDefinitionProvider: some(true),
      referencesProvider: some(true),
      documentHighlightProvider: some(true),
      workspaceSymbolProvider: some(true),
      executeCommandProvider: some(
        ExecuteCommandOptions(
          commands: @[RESTART_COMMAND, RECOMPILE_COMMAND, CHECK_PROJECT_COMMAND]
        )
      ),
      inlayHintProvider: some ServerCapabilitiesInlayHintProvider(
        kind: sihpOptions, options: InlayHintOptions(resolveProvider: some(false))
      ),
      documentSymbolProvider: some(true),
      codeActionProvider: some(true),
      documentFormattingProvider: some(getNphPath().isSome),
    )
  )
  # Support rename by default, but check if we can also support prepare
  result.capabilities.renameProvider =
    some ServerCapabilitiesRenameProvider(kind: srpBool, boolean: true)
  if params.capabilities.textDocument.isSome:
    let docCaps = params.capabilities.textDocument.unsafeGet()
    # Check if the client support prepareRename
    #TODO do the test on the action
    if docCaps.rename.isSome and docCaps.rename.get().prepareSupport.get(false):
      result.capabilities.renameProvider = some ServerCapabilitiesRenameProvider(
        kind: srpOptions, options: RenameOptions(prepareProvider: some true)
      )

  debug "Initialize completed."

  let ls = p.ls
  ls.lspServerCapabilities = result.capabilities
  ls.initialized = true

proc toCompletionItem(suggest: Suggest): CompletionItem =
  with suggest:
    CompletionItem(
      label: qualifiedPath[^1].strip(chars = {'`'}),
      kind: some nimSymToLSPKind(suggest).int,
      documentation: some CompletionItemDocumentation(kind: cidStr, str: doc),
      detail: some nimSymDetails(suggest),
    )

proc exportsForFile(ls: LanguageServer, path: Path, ns: Nimsuggest): seq[ExportedName] =
  ls.importCatalog.exportsFor(path.string, ns.nimsuggestPath, ns.version,
    if ns.project != nil: ns.project.nimblePaths.string else: "")

proc completion*(
    ls: LanguageServer, params: CompletionParams
): Future[seq[CompletionItem]] {.
    async: (
      raises: [
        ApplicationError, CancelledError, OSError, IOError, RegexError, NimsuggestError,
        UriParseError,
      ]
    )
.} =
  ls.checkInitialized()
  let path = params.textDocument.uri.uriToPath
  let document = ls.openFiles.getOrDefault(path)
  let generation = if document == nil: 0.uint else: document.edits
  with params.position:
    let nimsuggest = await ls.tryGetNimsuggest(path)
    if nimsuggest.isNone():
      return @[]
    if document != ls.openFiles.getOrDefault(path) or
        (document != nil and generation != document.edits):
      return @[]
    let ch = ls.getCharacter(path, line.int, character.int)
    if ch.isNone:
      return @[]
    let buffer = if generation > 0: ls.pathStorageLocation(path) else: ls.pathToStash(path)
    # Refresh the module graph before sug resolves an imported name (Nim 2.4.4).
    # Running the configured diagnostics backend here can spawn nim check on
    # each keystroke without updating nimsuggest's view of the unsaved file.
    if document != nil and document.importsChanged:
      discard await nimsuggest.get.chkFile(path, buffer)
      if document != ls.openFiles.getOrDefault(path) or generation != document.edits:
        return @[]
      document.importsChanged = false
    let completions =
      await nimsuggest.get.sug(path, buffer, line.int + 1, ch.get)
    result = completions.map(toCompletionItem)

    if ls.lspClientCapabilities.supportSignatureHelp() and
        nsCon in nimsuggest.get.capabilities:
      #show only unique overloads if we support signatureHelp
      var unique = initTable[string, CompletionItem]()
      for completion in result:
        if completion.label notin unique:
          unique[completion.label] = completion
      result = unique.values.toSeq

    if document != nil and document == ls.openFiles.getOrDefault(path) and
        generation == document.edits:
      result.addImportCompletions(document.bufferText, params.position, ch.get,
        ls.exportsForFile(path, nimsuggest.get))

proc toLocation*(suggest: Suggest): Location =
  return Location(uri: pathToUri(suggest.filePath), `range`: toLabelRange(suggest))

proc definition*(
    ls: LanguageServer, params: TextDocumentPositionParams
): Future[seq[Location]] {.
    async: (
      raises: [
        ApplicationError, CancelledError, OSError, IOError, RegexError,
        AsyncProcessError, NimsuggestError, UriParseError,
      ]
    )
.} =
  ls.checkInitialized()
  let path = params.textDocument.uri.uriToPath
  with params.position:
    let config = await ls.workspaceConfigurationWait()
    # `nim track` only works on files as saved on disk; it has no dirty-buffer
    # support. Use it only when the file is open and has no unsaved changes,
    # otherwise fall back to nimsuggest (which supports dirty buffers).
    let info = ls.openFiles.getOrDefault(path)
    if config.useNimTrack.get(false) and info != nil and not info.changed:
      let ch = ls.getCharacter(path, line.int, character.int)
      if ch.isNone:
        return @[]
      let projectFile = await info.projectFileWait()
      let timeout = config.timeout.get(REQUEST_TIMEOUT)
      let workingDir = await ls.getWorkingDir(projectFile)
      let nimPath = await ls.getNimPath(config, projectFile)
      if nimPath.isNone:
        return @[]
      result = (
        await track(
          projectFile,
          path,
          line.int + 1,
          ch.get,
          tmDef,
          nimPath = nimPath.get,
          workingDir = workingDir,
          timeout = timeout,
        )
      ).map(x => x.toUtf16Pos(ls).toLocation)
      return
    let ns = await ls.tryGetNimsuggest(path)
    if ns.isNone:
      return @[]
    let ch = ls.getCharacter(path, line.int, character.int)
    if ch.isNone:
      return @[]
    result = ns.get.def(path, ls.pathToStash(path), line.int + 1, ch.get).await().map(
        x => x.toUtf16Pos(ls).toLocation
      )

proc declaration*(
    ls: LanguageServer, params: TextDocumentPositionParams
): Future[seq[Location]] {.
    async: (
      raises: [
        ApplicationError, CancelledError, OSError, IOError, RegexError, NimsuggestError,
        UriParseError,
      ]
    )
.} =
  ls.checkInitialized()
  let path = params.textDocument.uri.uriToPath
  with params.position:
    let ns = await ls.tryGetNimsuggest(path)
    if ns.isNone:
      return @[]
    let ch = ls.getCharacter(path, line.int, character.int)
    if ch.isNone:
      return @[]
    result = ns.get
      .declaration(path, ls.pathToStash(path), line.int + 1, ch.get)
      .await()
      .map(x => x.toUtf16Pos(ls).toLocation)

proc expandAll*(
    ls: LanguageServer, params: TextDocumentPositionParams
): Future[ExpandResult] {.
    async: (
      raises:
        [CancelledError, OSError, IOError, RegexError, NimsuggestError, UriParseError]
    )
.} =
  let path = params.textDocument.uri.uriToPath
  with params.position:
    let ns = await ls.tryGetNimsuggest(path)
    if ns.isNone:
      return ExpandResult() #TODO make it optional
    let ch = ls.getCharacter(path, line.int, character.int)
    if ch.isNone:
      return ExpandResult()
    let expand = ns.get.expand(path, ls.pathToStash(path), line.int + 1, ch.get).await()

proc createRangeFromSuggest(suggest: Suggest): Range =
  result = range(suggest.line - 1, 0, suggest.endLine - 1, suggest.endCol)

proc fixIdentation(s: string, indent: int): string =
  result = s
    .split("\n")
    .mapIt(
      if (it != ""):
        repeat(" ", indent) & it
      else:
        it
    )
    .join("\n")

proc expand*(
    ls: LanguageServer, params: ExpandTextDocumentPositionParams
): Future[ExpandResult] {.
    async: (
      raises: [
        ApplicationError, CancelledError, OSError, IOError, RegexError, NimsuggestError,
        UriParseError,
      ]
    )
.} =
  ls.checkInitialized()
  let path = params.textDocument.uri.uriToPath
  with (params, params.position):
    let
      lvl = level.get(-1)
      tag =
        if lvl == -1:
          "all"
        else:
          $lvl
      ns = await ls.tryGetNimsuggest(path)
    if ns.isNone:
      return ExpandResult()
    let ch = ls.getCharacter(path, line.int, character.int)
    if ch.isNone:
      return ExpandResult()
    let expand = ns.get
      .expand(path, ls.pathToStash(path), line.int + 1, ch.get, fmt "  {tag}")
      .await()
    if expand.len != 0:
      result = ExpandResult(
        content: expand[0].doc.fixIdentation(character.int),
        range: expand[0].createRangeFromSuggest(),
      )

proc status*(
    ls: LanguageServer, params: NimLangServerStatusParams
): Future[NimLangServerStatus] {.async: (raises: [ApplicationError]).} =
  ls.checkInitialized()
  debug "Received status request"
  ls.getLspStatus()

proc extensionCapabilities*(
    ls: LanguageServer, _: NimLangServerCapabilitiesParams
): Future[seq[string]] {.async: (raises: [ApplicationError]).} =
  ls.checkInitialized()
  ls.extensionCapabilities.toSeq.mapIt($it)

proc extensionSuggest*(
    ls: LanguageServer, params: SuggestParams
): Future[SuggestResult] {.
    async: (raises: [ApplicationError, CancelledError, KeyError, OSError, RegexError])
.} =
  ls.checkInitialized()
  debug "[Extension Suggest]", params = params
  var projectFile = params.projectFile.Path
  if projectFile.len > 0 and projectFile notin ls.projectFiles:
    #test if just a regular file
    let info = ls.openFiles.getOrDefault(projectFile)
    if info != nil:
      projectFile = await info.projectFileWait()
      debug "[ExtensionSuggest] Found project file for ",
        file = params.projectFile, project = projectFile
    else:
      error "Project file must exists ", params = params
      return SuggestResult()

  template restart(ls: LanguageServer, projectFile: Path) =
    await ls.showMessage(fmt "Restarting nimsuggest {projectFile}", MessageType.Info)
    await ls.createOrRestartNimsuggest(projectFile, projectFile)

  case params.action
  of saRestart:
    ls.restart(projectFile)
    SuggestResult(actionPerformed: saRestart)
  of saRestartAll:
    let projectFiles = ls.projectFiles.keys.toSeq()
    for projectFile in projectFiles:
      ls.restart(projectFile)
    SuggestResult(actionPerformed: saRestartAll)
  of saNone:
    error "An action must be specified", params = params
    SuggestResult()

proc typeDefinition*(
    ls: LanguageServer, params: TextDocumentPositionParams
): Future[seq[Location]] {.
    async: (
      raises: [
        ApplicationError, CancelledError, OSError, IOError, RegexError, NimsuggestError,
        UriParseError,
      ]
    )
.} =
  ls.checkInitialized()
  let path = params.textDocument.uri.uriToPath
  with params.position:
    let ns = await ls.tryGetNimsuggest(path)
    if ns.isNone:
      return @[]
    let ch = ls.getCharacter(path, line.int, character.int)
    if ch.isNone:
      return @[]
    result = ns.get.`type`(path, ls.pathToStash(path), line.int + 1, ch.get).await().map(
        x => x.toUtf16Pos(ls).toLocation
      )

proc toSymbolInformation*(suggest: Suggest): SymbolInformation =
  with suggest:
    SymbolInformation(
      location: toLocation(suggest),
      kind: nimSymToLSPSymbolKind(suggest.symkind).int,
      name: suggest.name,
    )

proc documentSymbols*(
    ls: LanguageServer, params: DocumentSymbolParams
): Future[seq[SymbolInformation]] {.
    async: (
      raises: [
        ApplicationError, CancelledError, OSError, IOError, RegexError, NimsuggestError,
        UriParseError,
      ]
    )
.} =
  ls.checkInitialized()
  let path = params.textDocument.uri.uriToPath
  let ns = await ls.tryGetNimsuggest(path)
  if ns.isSome:
    ns.get().outlineFile(path, ls.pathToStash(path)).await().map(
      x => x.toUtf16Pos(ls).toSymbolInformation
    )
  else:
    @[]

proc fileCheckDelayImpl(
    ls: LanguageServer, path: Path
) {.
    async: (
      raises: [
        CancelledError, AsyncProcessError, AsyncStreamError, OSError, IOError,
        RegexError, NimsuggestError,
      ]
    )
.} =
  let info = ls.openFiles.getOrDefault(path)
  await sleepAsync(FILE_CHECK_DELAY)
  if info == ls.openFiles.getOrDefault(path):
    await ls.checkFile(info)

proc fileCheckDelay(
    ls: LanguageServer, path: Path
) {.
    async: (
      raises: [
        CancelledError, AsyncProcessError, AsyncStreamError, OSError, IOError,
        RegexError, NimsuggestError,
      ]
    )
.} =
  let conf = await ls.workspaceConfigurationWait()
  if not conf.autoCheckFile.get(false):
    return
  let info = ls.openFiles.getOrDefault(path)
  if info == nil:
    return
  let edits = info.edits
  # run only one file check at a time
  while info.fileCheck != nil and not info.fileCheck.finished():
    await info.fileCheck.cancelAndWait()
    if edits != info.edits:
      return
  # still open and same file info
  if info == ls.openFiles.getOrDefault(path):
    info.fileCheck = fileCheckDelayImpl(ls, path)
    await info.fileCheck

proc toMdLinks(s: string): string =
  result = s
  let matches = s.findAll(re2"`([^`<]*?)<([^`>]*?)>`_")
  for i in countdown(matches.high, matches.low):
    let match = matches[i]
    result[match.boundaries] = fmt"[{s[match.captures[0]]}]({s[match.captures[1]]})"

proc toMarkupContent(suggest: Suggest): MarkupContent =
  result = MarkupContent(kind: "markdown", value: "```nim\n")
  result.value.add suggest.qualifiedPath.join(".")
  if suggest.forth.len != 0:
    result.value.add ": "
    result.value.add suggest.forth
  result.value.add "\n```"

  if suggest.doc.len != 0:
    result.value.add "\n\n---\n"
    result.value.add toMdLinks(suggest.doc)

proc hover*(
    ls: LanguageServer, params: HoverParams
): Future[Option[Hover]] {.
    async: (
      raises: [
        ApplicationError, CancelledError, OSError, IOError, RegexError,
        AsyncProcessError, AsyncStreamError, NimsuggestError, UriParseError,
      ]
    )
.} =
  ls.checkInitialized()
  let path = params.textDocument.uri.uriToPath
  with params.position:
    let config = await ls.workspaceConfigurationWait()
    let nimsuggest = await ls.tryGetNimsuggest(path)
    if nimsuggest.isNone:
      return none(Hover)
    let ch = ls.getCharacter(path, line.int, character.int)
    if ch.isNone:
      return none(Hover)
    let suggestions =
      await nimsuggest.get().highlight(path, ls.pathToStash(path), line.int + 1, ch.get)
    if suggestions.len == 0:
      return none(Hover)
    var suggest = suggestions[0]
    if suggest.symkind == "skModule": # NOTE: skMoudle always return position (1, 0)
      return some(
        Hover(contents: HoverContents(kind: hcMarkup, markup: toMarkupContent(suggest)))
      )
    else:
      for s in suggestions:
        if s.line == line.int + 1:
          if s.column <= ch.get:
            suggest = s
          else:
            break
      var content = toMarkupContent(suggest)
      if suggest.symkind == "skMacro" and
          config.nimExpandMacro.get(NIM_EXPAND_MACRO_BY_DEFAULT):
        let expanded = await nimsuggest.get.expand(
          path, ls.pathToStash(path), suggest.line, suggest.column
        )
        if expanded.len > 0 and expanded[0].doc != "":
          # debug "Expanded macro", expanded = expanded[0].doc
          content.value.add &"```nim\n{expanded[0].doc}\n```"
        else:
          # debug "Couldnt expand the macro. Trying with nim expand", suggest = suggest[]
          let nimPath = await ls.getNimPath(config, path)
          if nimPath.isSome:
            let expanded = await nimExpandMacro(nimPath.get, suggest, path)
            content.value.add &"```nim\n{expanded}\n```"
      if suggest.section == ideDef and suggest.symkind in ["skProc"] and
          config.nimExpandArc.get(NIM_EXPAND_ARC_BY_DEFAULT):
        debug "#Expanding arc", suggest = suggest[]
        let nimPath = await ls.getNimPath(config, path)
        if nimPath.isSome:
          let expanded = await nimExpandArc(nimPath.get, suggest, path)
          let arcContent = "#Expanded arc \n" & expanded
          content.value.add &"```nim\n{arcContent}\n```"
      return some(
        Hover(
          contents: HoverContents(kind: hcMarkup, markup: content),
          range: some(toLabelRange(suggest.toUtf16Pos(ls))),
        )
      )

proc references*(
    ls: LanguageServer, params: ReferenceParams
): Future[seq[Location]] {.
    async: (
      raises: [
        ApplicationError, CancelledError, OSError, IOError, RegexError,
        AsyncProcessError, NimsuggestError, UriParseError,
      ]
    )
.} =
  ls.checkInitialized()
  let path = params.textDocument.uri.uriToPath
  with (params.position, params.context):
    let config = await ls.workspaceConfigurationWait()
    # `nim track` only works on files as saved on disk; it has no dirty-buffer
    # support. Use it only when the file is open and has no unsaved changes,
    # otherwise fall back to nimsuggest (which supports dirty buffers).
    let info = ls.openFiles.getOrDefault(path)
    if config.useNimTrack.get(false) and info != nil and not info.changed:
      let ch = ls.getCharacter(path, line.int, character.int)
      if ch.isNone:
        return @[]
      let projectFile = await info.projectFileWait()
      let mode = if includeDeclaration: tmDefUsages else: tmUsages
      let timeout = config.timeout.get(REQUEST_TIMEOUT)
      let workingDir = await ls.getWorkingDir(projectFile)
      let nimPath = await ls.getNimPath(config, projectFile)
      if nimPath.isNone:
        return @[]
      let refs = await track(
        projectFile,
        path,
        line.int + 1,
        ch.get,
        mode,
        nimPath = nimPath.get,
        workingDir = workingDir,
        timeout = timeout,
      )
      result = refs
        .filter(suggest => suggest.section != ideDef or includeDeclaration)
        .map(x => x.toUtf16Pos(ls).toLocation)
      return
    let nimsuggest = await ls.tryGetNimsuggest(path)
    if nimsuggest.isNone:
      return @[]
    let ch = ls.getCharacter(path, line.int, character.int)
    if ch.isNone:
      return @[]
    let refs =
      await nimsuggest.get.use(path, ls.pathToStash(path), line.int + 1, ch.get)
    result = refs.filter(suggest => suggest.section != ideDef or includeDeclaration).map(
        x => x.toUtf16Pos(ls).toLocation
      )

# https://microsoft.github.io/language-server-protocol/specifications/lsp/3.18/specification/#textDocument_prepareRename
proc prepareRename*(
    ls: LanguageServer, params: PrepareRenameParams
): Future[Option[Range]] {.
    async: (
      raises: [
        ApplicationError, CancelledError, OSError, IOError, RegexError, NimsuggestError,
        UriParseError,
      ]
    )
.} =
  ls.checkInitialized()
  let path = params.textDocument.uri.uriToPath
  with params.position:
    let nimsuggest = await ls.tryGetNimsuggest(path)
    if nimsuggest.isNone:
      return none(Range)
    let ch = ls.getCharacter(path, line.int, character.int)
    if ch.isNone:
      return none(Range)
    let def = await nimsuggest.get.def(path, ls.pathToStash(path), line.int + 1, ch.get)
    if def.len == 0:
      return none(Range)
    # Check if the symbol belongs to the project
    if ls.workspaceFolderOf(def[0].filePath).len > 0:
      return some def[0].toLocation().range
    none(Range)

proc rename*(
    ls: LanguageServer, params: RenameParams
): Future[WorkspaceEdit] {.
    async: (
      raises: [
        ApplicationError, CancelledError, KeyError, OSError, IOError, RegexError,
        AsyncProcessError, NimsuggestError, UriParseError,
      ]
    )
.} =
  ls.checkInitialized()
  # We reuse the references command as to not duplicate it  
  let references = await ls.references(
    ReferenceParams(
      context: ReferenceContext(includeDeclaration: true),
      textDocument: params.textDocument,
      position: params.position,
    )
  )
  # Build up list of edits that the client needs to perform for each file
  var edits = initTable[DocumentUri, seq[TextEdit]]()
  for reference in references:
    # Only rename symbols in the project.
    # If client supports prepareRename then an error will already have been thrown
    if ls.workspaceFolderOf(reference.uri.uriToPath()).len > 0:
      edits.mgetOrPut(reference.uri, @[]).add TextEdit(
        range: reference.range, newText: params.newName
      )
  result = WorkspaceEdit(changes: some edits)

proc convertInlayHintKind(kind: SuggestInlayHintKind): int =
  case kind
  of sihkType:
    result = 1
  of sihkParameter:
    result = 2
  of sihkException:
    # LSP doesn't have an exception inlay hint type, so we pretend (i.e. lie) that it is a type hint.
    result = 1

proc toInlayHint(suggest: SuggestInlayHint, configuration: NlsConfig): InlayHint =
  let hint_line = suggest.line - 1
  # TODO: how to convert column?
  var hint_col = suggest.column
  var suggest = suggest
  if suggest.label.contains("Error Type"):
    suggest.label = ""
  result = InlayHint(
    position: Position(line: uinteger(hint_line), character: uinteger(hint_col)),
    label: InlayHintLabel(kind: ihlStr, str: suggest.label),
    kind: some(convertInlayHintKind(suggest.kind)),
    paddingLeft: some(suggest.paddingLeft),
    paddingRight: some(suggest.paddingRight),
  )
  if suggest.kind == sihkException and suggest.label == "try " and
      configuration.inlayHints.isSome and
      configuration.inlayHints.get.exceptionHints.isSome and
      configuration.inlayHints.get.exceptionHints.get.hintStringLeft.isSome:
    result.label = InlayHintLabel(
      kind: ihlStr,
      str: configuration.inlayHints.get.exceptionHints.get.hintStringLeft.get,
    )
  if suggest.kind == sihkException and suggest.label == "!" and
      configuration.inlayHints.isSome and
      configuration.inlayHints.get.exceptionHints.isSome and
      configuration.inlayHints.get.exceptionHints.get.hintStringRight.isSome:
    result.label = InlayHintLabel(
      kind: ihlStr,
      str: configuration.inlayHints.get.exceptionHints.get.hintStringRight.get,
    )
  result.tooltip = some InlayHintTooltip(kind: ihtStr, str: suggest.tooltip)
  if suggest.allowInsert:
    result.textEdits = some(
      @[
        TextEdit(
          newText: suggest.label,
          `range`: Range(
            start: Position(line: uinteger(hint_line), character: uinteger(hint_col)),
            `end`: Position(line: uinteger(hint_line), character: uinteger(hint_col)),
          ),
        )
      ]
    )

proc inlayHint*(
    ls: LanguageServer, params: InlayHintParams
): Future[seq[InlayHint]] {.
    async: (
      raises: [
        ApplicationError, CancelledError, OSError, IOError, RegexError, NimsuggestError,
        UriParseError,
      ]
    )
.} =
  ls.checkInitialized()
  debug "inlayHint received..."
  let path = params.textDocument.uri.uriToPath
  with params.range:
    let
      configuration = await ls.workspaceConfigurationWait()
      nimsuggest = await ls.tryGetNimsuggest(path)

    if nimsuggest.isNone or nimsuggest.get.protocolVersion < 4 or
        not configuration.inlayHintsEnabled:
      return @[]
    let ch = ls.getCharacter(path, start.line.int, start.character.int)
    if ch.isNone:
      return @[]
    let suggestions = await nimsuggest.get.inlayHints(
      path,
      ls.pathToStash(path),
      start.line.int + 1,
      ch.get,
      `end`.line.int + 1,
      ch.get,
      " +exceptionHints +parameterHints",
    )
    result = suggestions
      .filter(
        x =>
          ((x.inlayHintInfo.kind == sihkType) and configuration.typeHintsEnabled) or (
            (x.inlayHintInfo.kind == sihkException) and
            configuration.exceptionHintsEnabled
          ) or (
            (x.inlayHintInfo.kind == sihkParameter) and
            configuration.parameterHintsEnabled
          )
      )
      .map(x => x.inlayHintInfo.toUtf16Pos(ls, path).toInlayHint(configuration))
      .filter(x => x.label.kind == ihlParts or x.label.str != "")

proc codeAction*(
    ls: LanguageServer, params: CodeActionParams
): Future[seq[CodeAction]] {.
    async:
      (raises: [ApplicationError, CancelledError, OSError, RegexError, UriParseError])
.} =
  ls.checkInitialized()
  let path = params.textDocument.uri.uriToPath
  let info = ls.openFiles.getOrDefault(path)
  let generation = if info == nil: 0.uint else: info.edits
  let projectFile = await ls.projectFileWait(path)
  let only = params.context.only.get(@[])
  if info != nil and info == ls.openFiles.getOrDefault(path) and generation == info.edits and
      (only.len == 0 or "quickfix" in only):
    let versioned = ls.lspClientCapabilities.workspace
      .get(WorkspaceClientCapabilities()).workspaceEdit
      .get(WorkspaceEditClientCapabilities()).documentChanges
      .get(false)
    if info.publishedDiagnostics.len > 0:
      let project = ls.projectFiles.getOrDefault(projectFile)
      let entries = if project != nil and project.ns != nil:
          ls.exportsForFile(path, project.ns)
        else: @stdExports
      result = importActions(
        info.bufferText, info.bufferVersion, info.publishedDiagnostics, params, versioned, entries
      )
  if only.len > 0 and "source" notin only:
    return
  result.add @[
    CodeAction(
      title: "Clean build",
      kind: some "source",
      command: some Command(
        title: "Clean build",
        command: RECOMPILE_COMMAND,
        arguments: some @[JsonString(LspJson.encode(projectFile.string))],
      ),
    ),
    CodeAction(
      title: "Refresh project errors",
      kind: some "source",
      command: some Command(
        title: "Refresh project errors",
        command: CHECK_PROJECT_COMMAND,
        arguments: some @[JsonString(LspJson.encode(projectFile.string))],
      ),
    ),
    CodeAction(
      title: "Restart nimsuggest",
      kind: some "source",
      command: some Command(
        title: "Restart nimsuggest",
        command: RESTART_COMMAND,
        arguments: some @[JsonString(LspJson.encode(projectFile.string))],
      ),
    ),
  ]

func projectFileArgument(params: ExecuteCommandParams): Option[Path] =
  let arguments = params.arguments.get(@[])
  if arguments.len == 0:
    return none(Path)
  try:
    some LspJson.decode(arguments[0].string, string).Path
  except SerializationError:
    none(Path)

proc executeCommand*(
    ls: LanguageServer, params: ExecuteCommandParams
): Future[Option[LspAny]] {.
    async: (
      raises: [
        ApplicationError, CancelledError, OSError, IOError, RegexError, NimsuggestError,
        AsyncProcessError, AsyncStreamError,
      ]
    )
.} =
  ls.checkInitialized()
  let projectFileArg = projectFileArgument(params)
  if projectFileArg.isNone:
    raise (ref ApplicationError)(
      code: ErrorCode.InvalidParams.int,
      msg: params.command & " expects the project file as its first argument",
    )
  let projectFile = projectFileArg.get
  case params.command
  of RESTART_COMMAND:
    debug "Restarting nimsuggest", projectFile = projectFile
    await ls.createOrRestartNimsuggest(projectFile, projectFile)
  of CHECK_PROJECT_COMMAND:
    debug "Checking project", projectFile = projectFile
    await ls.checkProject(projectFile)
  of RECOMPILE_COMMAND:
    debug "Clean build", projectFile = projectFile
    let project = ls.projectFiles.getOrDefault(projectFile)
    if project != nil and project.ns != nil:
      let token = ls.progressBegin(fmt "Compiling project {projectFile}")
      defer:
        ls.progressEnd(token)
      discard await project.ns.recompile()
      await ls.checkProject(projectFile)
  none(LspAny)

proc toSignatureInformation(suggest: Suggest): SignatureInformation =
  var fnKind, strParams: string
  var params = newSeq[ParameterInformation]()
  #TODO handle params. Ideally they are handled in the compiler but as fallback we could handle them as follows
  #notice we will need to also handle the  ',' and the back and forths between the client and the server
  if scanf(suggest.forth, "$*($*)", fnKind, strParams):
    for param in strParams.split(","):
      params.add(
        ParameterInformation(label: ParameterInformationLabel(kind: pilStr, str: param))
      )

  let name = suggest.qualifiedPath[^1].strip(chars = {'`'})
  let detail = suggest.forth.split(" ")
  var label = name
  if detail.len > 1:
    label = &"{fnKind} {name}({strParams})"
  #notice params is not used
  SignatureInformation(label: label, parameters: some newSeq[ParameterInformation]())

proc signatureHelp*(
    ls: LanguageServer, params: SignatureHelpParams
): Future[Option[SignatureHelp]] {.
    async: (
      raises: [
        ApplicationError, CancelledError, OSError, IOError, RegexError, NimsuggestError,
        UriParseError,
      ]
    )
.} =
  ls.checkInitialized()
  #TODO handle prev signature
  # if params.context.activeSignatureHelp.isSome:
  #   let prevSignature = params.context.activeSignatureHelp.get.signatures.get[params.context.activeSignatureHelp.get.activeSignature.get]
  #   debug "prevSignature ", prevSignature = $prevSignature.label
  # else:
  #   debug "no prevSignature"
  #only support signatureHelp if the client supports it
  # if docCaps.signatureHelp.isSome and docCaps.signatureHelp.get.contextSupport.get(false):
  #   result.capabilities.signatureHelpProvider = SignatureHelpOptions(
  #           triggerCharacters: some(@["(", ","])
  #   )
  if not ls.lspClientCapabilities.supportSignatureHelp():
    #Some clients doesnt support signatureHelp
    return none[SignatureHelp]()
  let path = params.textDocument.uri.uriToPath
  with params.position:
    let nimsuggest = await ls.tryGetNimsuggest(path)
    if nimsuggest.isNone:
      return none[SignatureHelp]()
    if nsCon notin nimsuggest.get.capabilities:
      #support signatureHelp only if the current version of Nimsuggest supports it.
      return none[SignatureHelp]()
    let ch = ls.getCharacter(path, line.int, character.int)
    if ch.isNone:
      return none[SignatureHelp]()
    let completions =
      await nimsuggest.get.con(path, ls.pathToStash(path), line.int + 1, ch.get)
    let signatures = completions.map(toSignatureInformation)
    if signatures.len() > 0:
      return some SignatureHelp(
        signatures: signatures,
        activeSignature: some uinteger(0),
        activeParameter: some uinteger(0),
      )
    else:
      return none[SignatureHelp]()

proc format*(
    ls: LanguageServer, nphPath: string, path: Path
): Future[Option[TextEdit]] {.
    async:
      (raises: [CancelledError, OSError, IOError, AsyncProcessError, AsyncStreamError])
.} =
  let filePath = ls.pathStorageLocation(path)
  if not fileExists(filePath):
    warn "File doenst exist ", filePath = filePath, path = path
    return none(TextEdit)

  debug "nph starts", nphPath = nphPath, filePath = filePath
  let process = await startProcess(
    nphPath,
    arguments = @[filePath.string],
    options = {UsePath},
    stderrHandle = AsyncProcess.Pipe,
  )
  let res = await process.waitForExit(InfiniteDuration)
  if res != 0:
    let err = string.fromBytes(process.stderrStream.read().await)
    error "There was an error trying to format the document. ", err = err
    await ls.showMessage(&"Error formating {path}:{err}", MessageType.Error)
    return none(TextEdit)

  #if enough time has passed since last modification, we skip the formatting:   
  let lastModified = getLastModificationTime(filePath.string)
  let timeSinceLastModified = getTime() - lastModified
  if timeSinceLastModified >= initDuration(seconds = 2):
    error "Skipping formatting because the file was modifyed long ago"
    return none(TextEdit)

  let formattedText = readFile(filePath.string)
  if formattedText.len < 2:
    error "Failed to format document", path = path
    return none(TextEdit)

  let fullRange = Range(
    start: Position(line: uinteger(0), character: uinteger(0)),
    `end`: Position(line: uintegerHigh, character: uintegerHigh),
  )
  debug "Formatting document", path = path, formattedText = formattedText
  some TextEdit(range: fullRange, newText: formattedText)

proc formatting*(
    ls: LanguageServer, params: DocumentFormattingParams
): Future[seq[TextEdit]] {.
    async: (
      raises: [
        ApplicationError, CancelledError, OSError, IOError, AsyncProcessError,
        AsyncStreamError, UriParseError,
      ]
    )
.} =
  ls.checkInitialized()
  debug "Received Formatting request"
  let nphPath = getNphPath()
  if nphPath.isNone:
    warn "Formatting requested but nph is not on the PATH",
      uri = params.textDocument.uri
    await ls.showMessage(
      "Formatting requires nph, which was not found on the PATH", MessageType.Warning
    )
    return @[]

  let formatTextEdit = await ls.format(nphPath.get(), params.textDocument.uri.uriToPath)
  if formatTextEdit.isSome:
    return @[formatTextEdit.get]

proc workspaceSymbol*(
    ls: LanguageServer, params: WorkspaceSymbolParams
): Future[seq[SymbolInformation]] {.
    async: (raises: [ApplicationError, CancelledError, NimsuggestError])
.} =
  ls.checkInitialized()
  let project = ls.projectFiles.getOrDefault(ls.lastNimsuggestProject)
  if project != nil and not project.failed:
    let symbols = await project.ns.globalSymbols(params.query)
    return symbols.map(x => x.toUtf16Pos(ls).toSymbolInformation)

proc toDocumentHighlight(suggest: Suggest): DocumentHighlight =
  DocumentHighlight(`range`: toLabelRange(suggest))

proc documentHighlight*(
    ls: LanguageServer, params: TextDocumentPositionParams
): Future[seq[DocumentHighlight]] {.
    async: (
      raises: [
        ApplicationError, CancelledError, OSError, IOError, RegexError, NimsuggestError,
        UriParseError,
      ]
    )
.} =
  ls.checkInitialized()
  let path = params.textDocument.uri.uriToPath
  with params.position:
    let nimsuggest = await ls.tryGetNimsuggest(path)
    if nimsuggest.isNone:
      return @[]
    let ch = ls.getCharacter(path, line.int, character.int)
    if ch.isNone:
      return @[]
    let suggestLocations =
      await nimsuggest.get.highlight(path, ls.pathToStash(path), line.int + 1, ch.get)
    result = suggestLocations.map(x => x.toUtf16Pos(ls).toDocumentHighlight)

#proc extractId(id: JsonNode): int {.raises: [ValueError].} =
#  if id.kind == JInt:
#    result = id.getInt
#  if id.kind == JString:
#    discard parseInt(id.getStr, result)

proc shutdown*(
    ls: LanguageServer
): Future[void] {.async: (raises: [ApplicationError]).} =
  ls.checkInitialized()
  debug "Shutting down"
  ls.isShutdown = true
  await ls.shutdownNimsuggest()
  # let id = input{"id"}.extractId
  trace "Shutdown complete"

proc exit*(
    p: tuple[ls: LanguageServer, onExit: OnExitCallback]
): Future[void] {.async: (raises: [IOError, OSError]).} =
  if not p.ls.isShutdown:
    debug "Received an exit request without prior shutdown request"
  await p.ls.shutdownNimsuggest()
  debug "Quitting process"
  await p.onExit()

proc startNimbleProcess(
    ls: LanguageServer, args: seq[string]
): Future[AsyncProcessRef] {.
    async: (raises: [CancelledError, OSError, AsyncProcessError])
.} =
  await startProcess(
    "nimble",
    arguments = args,
    options = {UsePath},
    workingDir =
      if ls.workspaceFolders.len > 0:
        ls.workspaceFolders[0].string
      else:
        "",
    stdoutHandle = AsyncProcess.Pipe,
    stderrHandle = AsyncProcess.Pipe,
  )

proc tasks*(
    ls: LanguageServer
): Future[seq[NimbleTask]] {.
    async: (
      raises:
        [ApplicationError, CancelledError, OSError, AsyncProcessError, AsyncStreamError]
    )
.} =
  ls.checkInitialized()
  debug "Received tasks ", workspaceFolders = ls.workspaceFolders
  delEnv "NIMBLE_DIR"
  let process = await ls.startNimbleProcess(@["tasks"])
  let res =
    await process.waitForExit(InfiniteDuration) #TODO handle error (i.e. no nimble file)
  let output = await process.stdoutStream.readLine()
  var name, desc: string
  for line in output.splitLines:
    if scanf(line, "$+  $*", name, desc):
      #first run of nimble tasks can compile nim and output the result of the compilation
      if name.isWord:
        result.add NimbleTask(name: name.strip(), description: desc.strip())
  await process.shutdownChildProcess()

proc runTask*(
    ls: LanguageServer, params: RunTaskParams
): Future[RunTaskResult] {.
    async: (
      raises: [
        ApplicationError, CancelledError, ValueError, OSError, AsyncProcessError,
        AsyncStreamError,
      ]
    )
.} =
  ls.checkInitialized()
  let process = await ls.startNimbleProcess(params.command)
  let res = await process.waitForExit(InfiniteDuration)
  result.command = params.command
  let prefix = "\""
  while not process.stdoutStream.atEof():
    var lines = process.stdoutStream.readLine().await.splitLines
    for line in lines.mitems:
      if line.startsWith(prefix):
        line = line.unescape(prefix)
      if line != "":
        result.output.add line

  debug "Ran nimble cmd/task", command = $params.command, output = $result.output
  await process.shutdownChildProcess()

proc listTests*(
    ls: LanguageServer, params: ListTestsParams
): Future[ListTestsResult] {.
    async: (
      raises: [
        ApplicationError, CancelledError, ValueError, OSError, IOError,
        AsyncProcessError, AsyncStreamError,
      ]
    )
.} =
  ls.checkInitialized()
  let config = await ls.workspaceConfigurationWait()
  let nimPath =
    await ls.getNimPath(config, getFullPath(params.entryPoint, ls.workspaceFolders))
  if nimPath.isNone:
    error "Nim path not found when listing tests"
    return ListTestsResult(
      projectInfo: TestProjectInfo(
        entryPoint: params.entryPoint, suites: initTable[string, TestSuiteInfo]()
      )
    )
  let testProjectInfo =
    await listTests(params.entryPoint, nimPath.get(), ls.workspaceFolders)
  result.projectInfo = testProjectInfo

proc runTests*(
    ls: LanguageServer, params: RunTestParams
): Future[RunTestProjectResult] {.
    async: (
      raises: [
        ApplicationError, CancelledError, ValueError, OSError, IOError,
        AsyncProcessError, AsyncStreamError,
      ]
    )
.} =
  ls.checkInitialized()
  let config = await ls.workspaceConfigurationWait()
  let nimPath =
    await ls.getNimPath(config, getFullPath(params.entryPoint, ls.workspaceFolders))
  if nimPath.isNone:
    error "Nim path not found when running tests"
    return RunTestProjectResult()
  await runTests(
    params.entryPoint,
    nimPath.get(),
    params.suiteName,
    params.testNames.get(@[]),
    ls.workspaceFolders,
    ls,
  )

proc cancelTest*(
    ls: LanguageServer
): Future[CancelTestResult] {.async: (raises: [ApplicationError]).} =
  ls.checkInitialized()
  debug "Cancelling test"
  if ls.testRunProcess.isSome:
    #No need to cancel the runTests request. The client should handle it.
    let process = ls.testRunProcess.get
    ls.testRunProcess = none(AsyncProcessRef)
    if process.running().get(false):
      let res = process.terminate()
      if res.isErr:
        warn "Failed to stop the test run", error = $res.error
    CancelTestResult(cancelled: true)
  else:
    CancelTestResult(cancelled: false)

#Notifications
proc initialized*(
    ls: LanguageServer, _: InitializedParams
): Future[void] {.async: (raises: [ApplicationError, CancelledError]).} =
  ls.checkInitialized()
  debug "Client initialized."
  let changeConf = maybeRegisterCapabilityDidChangeConfiguration(ls)
  let watchFiles = maybeRegisterCapabilityDidChangeWatchedFiles(ls)
  let reqConf = maybeRequestConfigurationFromClient(ls)
  await allFutures(changeConf, watchFiles, reqConf)

proc cancelRequest*(
    ls: LanguageServer, params: CancelParams
): Future[void] {.async: (raises: [ApplicationError]).} =
  ls.checkInitialized()
  let pr = ls.pendingRequests.getOrDefault(params.id)
  if pr.request != nil:
    debug "Cancelling: ", id = params.id
    await pr.request.cancelAndWait()
    withValue(ls.pendingRequests, params.id, valuePtr):
      valuePtr.state = prsCancelled
      valuePtr.endTime = now()

proc setTrace*(
    ls: LanguageServer, params: SetTraceParams
) {.async: (raises: [ApplicationError]).} =
  ls.checkInitialized()
  debug "setTrace", value = params.value

func importLines(text: string): seq[string] =
  for line in text.splitLines:
    let trimmed = line.strip()
    if trimmed.startsWith("import ") or trimmed.startsWith("from "):
      result.add trimmed

proc didChange*(
    ls: LanguageServer, params: DidChangeTextDocumentParams
): Future[void] {.
    async: (
      raises: [
        ApplicationError, CancelledError, AsyncProcessError, AsyncStreamError, OSError,
        IOError, RegexError, NimsuggestError, UriParseError,
      ]
    )
.} =
  ls.checkInitialized()
  with params:
    let path = textDocument.uri.uriToPath
    let info = ls.openFiles.getOrDefault(path)
    if info == nil:
      return
    if contentChanges.len == 0:
      return
    inc info.edits
    info.fingerTable = @[]
    let text = contentChanges[0].text
    info.importsChanged = info.importsChanged or importLines(info.bufferText) != importLines(text)
    info.bufferText = text
    info.bufferVersion = textDocument.version
    info.publishedDiagnostics.setLen(0)
    let file = open(ls.pathStorageLocation(path).string, fmWrite)
    try:
      for line in text.splitLines:
        info.fingerTable.add line.createUTFMapping()
        file.writeLine line
    finally:
      file.close()
    info.changed =
      try:
        text != readFile(path.string)
      except IOError:
        true
    await ls.fileCheckDelay(path)

proc willSaveWaitUntil*(
    ls: LanguageServer, params: WillSaveTextDocumentParams
): Future[seq[TextEdit]] {.
    async: (
      raises: [
        ApplicationError, CancelledError, OSError, IOError, AsyncProcessError,
        AsyncStreamError, UriParseError,
      ]
    )
.} =
  ls.checkInitialized()
  debug "Received willSaveWaitUntil request"

  let
    path = params.textDocument.uri.uriToPath
    config = await ls.workspaceConfigurationWait()
    nphPath = getNphPath()

  let shouldFormat =
    nphPath.isSome and ls.lspServerCapabilities.documentFormattingProvider.get(false) and
    config.formatOnSave.get(false)

  if shouldFormat:
    debug "Formatting document before save", path = path
    let formatTextEdit = await ls.format(nphPath.get(), path)
    if formatTextEdit.isSome:
      return @[formatTextEdit.get]

  return @[]

proc didSave*(
    ls: LanguageServer, params: DidSaveTextDocumentParams
): Future[void] {.
    async: (
      raises:
        [ApplicationError, CancelledError, OSError, IOError, RegexError, UriParseError]
    )
.} =
  ls.checkInitialized()
  ls.importCatalog.invalidate()
  let
    path = params.textDocument.uri.uriToPath
    config = await ls.workspaceConfigurationWait()
  let nimsuggest = await ls.tryGetNimsuggest(path)

  if nimsuggest.isNone:
    return

  let info = ls.openFiles.getOrDefault(path)
  if info != nil:
    info.changed = false
  traceAsyncErrors nimsuggest.get.changed(path)

  let useNimCheck = config.useNimCheck.get(USE_NIM_CHECK_BY_DEFAULT)
  if config.checkOnSave.get(true) and (useNimCheck or not ls.watchingFiles):
    debug "Checking project", path = path
    traceAsyncErrors ls.checkProject(path)

proc didClose*(
    ls: LanguageServer, params: DidCloseTextDocumentParams
): Future[void] {.async: (raises: [ApplicationError, UriParseError]).} =
  ls.checkInitialized()
  await ls.didCloseFile(params.textDocument.uri.uriToPath)

proc didOpen*(
    ls: LanguageServer, params: DidOpenTextDocumentParams
): Future[void] {.
    async: (
      raises:
        [ApplicationError, CancelledError, OSError, IOError, RegexError, UriParseError]
    )
.} =
  ls.checkInitialized()
  await ls.didOpenFile(
    params.textDocument.uri.uriToPath, params.textDocument.text,
    params.textDocument.version,
  )

proc didChangeWatchedFiles*(
    ls: LanguageServer, params: DidChangeWatchedFilesParams
): Future[void] {.async: (raises: [ApplicationError, CancelledError]).} =
  ls.checkInitialized()
  debug "Watched files changed", changes = params.changes.len
  ls.importCatalog.invalidate()
  let conf = await ls.workspaceConfigurationWait()
  if conf.autoCheckProject.get(true) and conf.checkOnSave.get(true) and
      not conf.useNimCheck.get(USE_NIM_CHECK_BY_DEFAULT):
    ls.markNimsuggestsStale()

proc didChangeWorkspaceFolders*(
    ls: LanguageServer, params: DidChangeWorkspaceFoldersParams
): Future[void] {.async: (raises: [ApplicationError, CancelledError, UriParseError]).} =
  ls.checkInitialized()
  for folder in params.event.removed:
    let path = folder.uri.uriToPath
    ls.workspaceFolders.keepItIf(it != path)
  for folder in params.event.added:
    let path = folder.uri.uriToPath
    if path notin ls.workspaceFolders:
      ls.workspaceFolders.add path
  debug "Workspace folders changed", workspaceFolders = ls.workspaceFolders
  for path, file in ls.openFiles:
    file.projectFile = ls.getProjectFile(path)
    file.nimsuggestProject = Path("")
  ls.sendStatusChanged()
  let conf = await ls.workspaceConfigurationWait()
  if conf.maxNimsuggestProcesses.get(NIM_MAX_NS_PROCESSES) != 0:
    await ls.stopNimsuggests()

proc didChangeConfiguration*(
    ls: LanguageServer, params: DidChangeConfigurationParams
): Future[void] {.async: (raises: [ApplicationError, CancelledError]).} =
  ls.checkInitialized()
  debug "Changed configuration: ", settings = params.settings.string
  if ls.usePullConfigurationModel:
    await ls.maybeRequestConfigurationFromClient()
  else:
    #the client pushes its settings, so this is the only place they come from
    let
      hadConfiguration = ls.workspaceConfigurationReady.finished
      oldConfiguration = ls.workspaceConfiguration
    ls.setWorkspaceConfiguration(parseSettings(params.settings))
    if hadConfiguration: #the first configuration is not a change
      await handleConfigurationChanges(ls, oldConfiguration, ls.workspaceConfiguration)
