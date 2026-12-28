import
  std/[options, json, os, sequtils, strutils, strformat],
  chronos/asyncproc,
  json_rpc/[rpcclient],
  unittest2,
  ../[nimlangserver, ls, utils],
  ../protocol/[types, enums],
  ./[lspsocketclient, testhelpers]

const CallTimeout = 30.seconds

proc callTimeout(client: LspSocketClient, name: string, params: JsonNode): JsonNode =
  waitFor client.call(name, params).wait(CallTimeout)

suite "LSP endpoints":
  let cmdParams =
    CommandLineParams(mode: some lsp, transport: some socket, port: getNextFreePort())
  let ls = main(cmdParams)
  let client = newLspSocketClient()
  client.registerNotification(
    "window/showMessage", "window/workDoneProgress/create", "workspace/configuration",
    "extension/statusUpdate", "textDocument/publishDiagnostics", "$/progress",
  )
  waitFor client.connect("localhost", cmdParams.port)

  let initParams =
    %*{
      "processId": %getCurrentProcessId(),
      "rootUri": fixtureUri("projects/hw/"),
      "capabilities":
        {"window": {"workDoneProgress": false}, "workspace": {"configuration": true}},
    }
  discard waitFor client.initialize(initParams)
  ls.setWorkspaceConfiguration(NlsConfig())
  client.notify("initialized", newJObject())

  let
    helloWorldFile = "projects/hw/hw.nim"
    helloWorldUri = fixtureUri(helloWorldFile)
  client.openFile(helloWorldFile)

  suiteTeardown:
    waitFor ls.shutdownNimsuggest()

  test "textDocument/typeDefinition answers for a typed symbol":
    let locations = LspJson.decode(
      $client.callTimeout(
        "textDocument/typeDefinition", %positionParams(helloWorldUri, 8, 2)
      ),
      seq[Location],
    )
    for location in locations:
      check location.uri.string.len > 0

  test "textDocument/declaration answers with the declaring location":
    let locations = LspJson.decode(
      $client.callTimeout(
        "textDocument/declaration", %positionParams(helloWorldUri, 1, 6)
      ),
      seq[Location],
    )
    check locations.len == 1
    check locations.len >= 1 and locations[0].uri == helloWorldUri
    check locations.len >= 1 and locations[0].range.start.line.int == 0

  test "textDocument/documentSymbol lists the symbols of the file":
    let params = %*{"textDocument": {"uri": helloWorldUri}}
    let symbols = to(
      client.callTimeout("textDocument/documentSymbol", %params), seq[SymbolInformation]
    )
    check symbols.len > 0
    check symbols.anyIt(it.name == "helloProc")
    check symbols.anyIt(it.name == "Obj")
    for symbol in symbols:
      check symbol.location.uri == helloWorldUri

  test "textDocument/documentHighlight answers for a symbol":
    let highlights = to(
      client.callTimeout(
        "textDocument/documentHighlight", %positionParams(helloWorldUri, 3, 0)
      ),
      seq[DocumentHighlight],
    )
    for highlight in highlights:
      check highlight.range.start.line.int >= 0

  test "textDocument/signatureHelp answers inside a call":
    let params =
      %*{
        "textDocument": {"uri": helloWorldUri},
        "position": {"line": 1, "character": 11},
        "context": {"triggerKind": 1, "isRetrigger": false},
      }
    let response = client.callTimeout("textDocument/signatureHelp", %params)
    check response.kind in {JObject, JNull}

  test "textDocument/inlayHint answers for a range":
    let params =
      %*{
        "textDocument": {"uri": helloWorldUri},
        "range":
          {"start": {"line": 0, "character": 0}, "end": {"line": 10, "character": 0}},
      }
    let hints = client.callTimeout("textDocument/inlayHint", %params)
    for hint in hints.getElems:
      check hint{"label"}.getStr.len > 0

  test "textDocument/codeAction answers for a range":
    let params =
      %*{
        "textDocument": {"uri": helloWorldUri},
        "range":
          {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 1}},
        "context": {"diagnostics": []},
      }
    let actions =
      to(client.callTimeout("textDocument/codeAction", %params), seq[CodeAction])
    for action in actions:
      check action.title.len > 0

  test "workspace/symbol answers a query":
    let params = %*{"query": "bbb"}
    let symbols =
      to(client.callTimeout("workspace/symbol", %params), seq[SymbolInformation])
    for symbol in symbols:
      check symbol.name.len > 0

  test "extension/status reports the running nimsuggest instances":
    let status =
      to(client.callTimeout("extension/status", newJObject()), NimLangServerStatus)
    check status.version == LSPVersion
    check status.nimsuggestInstances.len > 0
    check status.nimsuggestInstances.anyIt(it.projectFile.endsWith("hw.nim"))

  test "extension/capabilities lists the extension capabilities":
    let capabilities =
      to(client.callTimeout("extension/capabilities", newJObject()), seq[string])
    check capabilities.len > 0
    check "RestartSuggest" in capabilities

  test "$/setTrace is accepted and the server keeps serving":
    defer:
      client.notify("$/setTrace", %*{"value": "off"})

    client.notify("$/setTrace", %*{"value": "verbose"})
    let status =
      to(client.callTimeout("extension/status", newJObject()), NimLangServerStatus)
    check status.version == LSPVersion

  test "textDocument/didSave is accepted and the server keeps serving":
    client.notify(
      "textDocument/didSave",
      %*{
        "textDocument": {"uri": helloWorldUri},
        "text": readFile("tests" / helloWorldFile),
      },
    )
    let status =
      to(client.callTimeout("extension/status", newJObject()), NimLangServerStatus)
    check status.version == LSPVersion

  test "textDocument/willSaveWaitUntil answers with edits":
    let params =
      %*{
        "textDocument": {"uri": helloWorldUri}, "reason": 1
      }
    let edits =
      to(client.callTimeout("textDocument/willSaveWaitUntil", %params), seq[TextEdit])
    for edit in edits:
      check edit.newText.len >= 0

  test "workspace/executeCommand runs a project check":
    let params =
      %*{"command": CHECK_PROJECT_COMMAND, "arguments": [%uriToPath(helloWorldUri)]}
    discard client.callTimeout("workspace/executeCommand", %params)
    let status =
      to(client.callTimeout("extension/status", newJObject()), NimLangServerStatus)
    check status.version == LSPVersion

  test "workspace/executeCommand recompiles a project it doesn't know":
    let params =
      %*{"command": RECOMPILE_COMMAND, "arguments": [%"/tmp/not-a-project.nim"]}
    discard client.callTimeout("workspace/executeCommand", %params)
    let status =
      to(client.callTimeout("extension/status", newJObject()), NimLangServerStatus)
    check status.version == LSPVersion

  test "workspace/executeCommand without arguments is answered with an error":
    let params = %*{"command": RECOMPILE_COMMAND, "arguments": []}
    var raised = false
    try:
      discard client.callTimeout("workspace/executeCommand", %params)
    except JsonRpcError as ex:
      raised = true
      check "-32602" in ex.msg
    check raised

  test "workspace/executeCommand with a project file that is not a string is answered with an error":
    let params = %*{"command": CHECK_PROJECT_COMMAND, "arguments": [1]}
    var raised = false
    try:
      discard client.callTimeout("workspace/executeCommand", %params)
    except JsonRpcError as ex:
      raised = true
      check "-32602" in ex.msg
    check raised

  test "a request with an invalid uri is answered with an error":
    for uri in ["untitled:Foo", "file://somehost/hw.nim"]:
      var raised = false
      try:
        discard client.callTimeout(
          "textDocument/hover", %positionParams(uri.DocumentUri, 0, 0)
        )
      except JsonRpcError as ex:
        raised = true
        check "-32602" in ex.msg
      check raised

  test "a notification with an invalid uri does not stop the server":
    let openFiles = ls.openFiles.len
    let doc = %*{"uri": "untitled:Foo", "languageId": "nim", "version": 1, "text": ""}
    client.notify("textDocument/didOpen", %*{"textDocument": doc})
    client.notify(
      "textDocument/didChange",
      %*{"textDocument": doc, "contentChanges": [{"text": "echo 1"}]},
    )
    client.notify("textDocument/didSave", %*{"textDocument": doc})
    client.notify("textDocument/didClose", %*{"textDocument": doc})

    discard client.callTimeout("extension/status", newJObject())
    check ls.openFiles.len == openFiles

  test "textDocument/didClose removes the file from the open set":
    let other = "projects/hw/useRoot.nim"
    let otherUri = fixtureUri(other)
    client.notify("textDocument/didOpen", %createDidOpenParams(other))
    check waitUntil(other.fixturePath in ls.openFiles)

    client.notify("textDocument/didClose", %*{"textDocument": {"uri": otherUri}})
    check waitUntil(other.fixturePath notin ls.openFiles)

  test "another spelling of an open file's uri is the same file":
    let other = "projects/hw/useRoot.nim"
    var params = createDidOpenParams(other)
    params.textDocument.uri = ($fixtureUri(other)).replace(".nim", "%2Enim").DocumentUri
    client.notify("textDocument/didOpen", %params)
    check waitUntil(other.fixturePath in ls.openFiles)

    client.notify(
      "textDocument/didClose", %*{"textDocument": {"uri": fixtureUri(other)}}
    )
    check waitUntil(other.fixturePath notin ls.openFiles)

  test "A request for a file that was never opened is answered":
    let unopened = fixtureUri("projects/hw/willCrash.nim")
    discard client.callTimeout(
      "textDocument/documentSymbol", %*{"textDocument": {"uri": unopened}}
    )
    let status =
      to(client.callTimeout("extension/status", newJObject()), NimLangServerStatus)
    check status.version == LSPVersion

  test "only the files nimsuggest can handle are opened":
    let dir = fixturePath("projects/hw")
    for name in ["nim.cfg", "hw.nim.cfg", "README.md", "noext"]:
      waitFor ls.didOpenFile(dir / name.Path, "--threads:on\n")
      check dir / name.Path notin ls.openFiles
    for name in ["other.nim", "other.nims", "other.nimble"]:
      waitFor ls.didOpenFile(dir / name.Path, "")
      check dir / name.Path in ls.openFiles
      waitFor ls.didCloseFile(dir / name.Path)

  test "A position past the end of the file is answered, not crashed on":
    discard client.callTimeout(
      "textDocument/hover", %positionParams(helloWorldUri, 9999, 9999)
    )
    let status =
      to(client.callTimeout("extension/status", newJObject()), NimLangServerStatus)
    check status.version == LSPVersion

  test "Concurrent requests are all answered":
    var pending: seq[Future[JsonNode]]
    for i in 0 ..< 10:
      pending.add client.call("extension/status", newJObject())
    waitFor allFutures(pending).wait(CallTimeout)
    for fut in pending:
      check fut.read().kind == JObject

  test "An unknown notification leaves the server serving":
    client.notify("textDocument/thisMethodDoesNotExist", newJObject())
    let status =
      to(client.callTimeout("extension/status", newJObject()), NimLangServerStatus)
    check status.version == LSPVersion

  test "extension/macroExpand expands a macro application":
    let params =
      %*{"textDocument": {"uri": helloWorldUri}, "position": {"line": 21, "character": 0}}
    let expanded =
      to(client.callTimeout("extension/macroExpand", %params), ExpandResult)
    check expanded.content.contains("helloProc")
    check expanded.content.contains("Hello")

  test "workspace/didChangeConfiguration is accepted and the server keeps serving":
    let previousConfiguration = ls.workspaceConfiguration
    defer:
      ls.workspaceConfiguration = previousConfiguration

    client.notify(
      "workspace/didChangeConfiguration",
      %*{"settings": {"nim": {"nimsuggestIdleTimeout": 120000}}},
    )
    let status =
      to(client.callTimeout("extension/status", newJObject()), NimLangServerStatus)
    check status.version == LSPVersion

  test "extension/cancelTest reports nothing to cancel when no test is running":
    let res =
      to(client.callTimeout("extension/cancelTest", newJObject()), CancelTestResult)
    check res.cancelled == false

  test "extension/cancelTest stops a running test":
    let entryPoint =
      absolutePath("tests" / "projects" / "testrunner" / "tests" / "sampletests.nim")
    let running = client.call("extension/runTests", %RunTestParams(entryPoint: entryPoint))
    check waitUntil(ls.testRunProcess.isSome, CallTimeout)
    let process = ls.testRunProcess.get

    let res =
      to(client.callTimeout("extension/cancelTest", newJObject()), CancelTestResult)
    check res.cancelled
    discard waitFor running.wait(CallTimeout)
    check process.running() == AsyncProcessResult[bool].ok(false)
    check ls.testRunProcess.isNone

  test "A request whose handler throws is answered with a JSON-RPC error":
    var raised = false
    try:
      discard client.callTimeout(
        "textDocument/hover", %*{"position": {"line": 0, "character": 0}}
      )
    # XXX catch RpcResponseError in json-rpc next 0.8
    except JsonRpcError as ex:
      raised = true
      #check ex.error{"code"}.getInt == -32603
      #check ex.error{"message"}.getStr.len > 0
    check raised

  test "The server keeps serving after a handler has thrown":
    let status =
      to(client.callTimeout("extension/status", newJObject()), NimLangServerStatus)
    check status.version == LSPVersion

  test "$/cancelRequest cancels an in-flight request":
    proc cancellableCompletion(ls: LanguageServer, found: var RequestId): bool =
      for id, request in ls.pendingRequests:
        if request.name == "textDocument/completion" and request.state == prsOnGoing and
            request.request != nil:
          found = id
          return true
      false

    let pending =
      client.call("textDocument/completion", %positionParams(helloWorldUri, 2, 0))
    var target: RequestId
    check waitUntil(ls.cancellableCompletion(target))

    client.notify("$/cancelRequest", %*{"id": target.num})
    check waitUntil(ls.pendingRequests[target].state == prsCancelled)

    var failure: ref CatchableError
    try:
      discard waitFor pending.wait(30.seconds)
    except CatchableError as exc:
      failure = exc
    check failure != nil
    check $(ord(RequestCancelled)) in failure.msg

  test "textDocument/formatting returns an edit for the whole file":
    if findExe("nph") == "":
      skip()
    else:
      let
        plainFile = "projects/hw/useRoot.nim"
        plainUri = fixtureUri(plainFile)
      defer:
        client.notify("textDocument/didClose", %*{"textDocument": {"uri": plainUri}})
        discard waitUntil(plainFile.fixturePath notin ls.openFiles)

      client.notify("textDocument/didOpen", %createDidOpenParams(plainFile))
      check waitUntil(plainFile.fixturePath in ls.openFiles)
      client.notify(
        "textDocument/didChange",
        %*{
          "textDocument": {"uri": plainUri, "version": 2},
          "contentChanges": [{"text": readFile("tests" / plainFile)}],
        },
      )
      check waitUntil(
        plainFile.fixturePath in ls.openFiles and
          ls.openFiles[plainFile.fixturePath].edits > 0
      )

      let params =
        %*{
          "textDocument": {"uri": plainUri},
          "options": {"tabSize": 2, "insertSpaces": true},
        }
      let edits =
        to(client.callTimeout("textDocument/formatting", %params), seq[TextEdit])
      check edits.len == 1
      check edits[0].newText.contains("root.nim")

  test "textDocument/formatting answers when nph is not on the PATH":
    # initialize only advertises formatting when nph is found, but a client can
    # still send the request, and nph can go missing after startup. Unwrapping
    # the missing path used to raise a Defect that exited the server.
    let savedPath = getEnv("PATH")
    defer:
      putEnv("PATH", savedPath)
    var kept: seq[string]
    for entry in savedPath.split(PathSep):
      if not fileExists(entry / "nph".addFileExt(ExeExt)):
        kept.add entry
    putEnv("PATH", kept.join($PathSep))
    check findExe("nph") == ""

    let params =
      %*{
        "textDocument": {"uri": helloWorldUri},
        "options": {"tabSize": 2, "insertSpaces": true},
      }
    let edits = client.callTimeout("textDocument/formatting", %params)
    check edits.kind == JArray and edits.len == 0

    let status =
      to(client.callTimeout("extension/status", newJObject()), NimLangServerStatus)
    check status.version == LSPVersion

  test "a definition request on a non ascii identifier resolves to its declaration":
    let locations = LspJson.decode(
      $client.callTimeout(
        "textDocument/definition", %positionParams(helloWorldUri, 1, 6)
      ),
      seq[Location],
    )
    check locations.len == 1
    check locations.len >= 1 and locations[0].uri.string.contains("hw.nim")
    check locations.len >= 1 and locations[0].range.start.line.int == 0

  test "documentSymbol reports a non ascii symbol at a UTF-16 offset":
    let params = %*{"textDocument": {"uri": helloWorldUri}}
    let symbols = to(
      client.callTimeout("textDocument/documentSymbol", %params), seq[SymbolInformation]
    )
    let nonAscii = symbols.filterIt(it.name == "a안녕")
    check nonAscii.len == 1
    check nonAscii[0].location.range.start.line.int == 0
    check nonAscii[0].location.range.start.character.int == 5

  test "inlayHint answers for exactly the requested range":
    proc hintLines(startLine, startCol, endLine, endCol: int): seq[int] =
      let params =
        %*{
          "textDocument": {"uri": helloWorldUri},
          "range": {
            "start": {"line": startLine, "character": startCol},
            "end": {"line": endLine, "character": endCol},
          },
        }
      client.callTimeout("textDocument/inlayHint", params).mapIt(
        it["position"]["line"].getInt
      )

    # "var bbb = 100" is on line 2 and "let a안녕bcd = 0" on line 35, the last one
    check hintLines(2, 0, 2, 13) == @[2]
    check hintLines(1, 10, 2, 0).len == 0
    check hintLines(35, 0, 35, 14) == @[35]
    check hintLines(35, 0, 36, 0) == @[35]
    check hintLines(35, 0, 100, 0) == @[35]

  test "documentHighlight reports UTF-16 columns for a non ascii identifier":
    let highlights = to(
      client.callTimeout(
        "textDocument/documentHighlight", %positionParams(helloWorldUri, 1, 6)
      ),
      seq[DocumentHighlight],
    )
    let onCallLine = highlights.filterIt(it.range.start.line.int == 1)
    check onCallLine.len > 0
    check onCallLine.anyIt(it.range.start.character.int == 6)
    check not onCallLine.anyIt(it.range.start.character.int == 10)

  test "didChange replaces the whole document and later requests see it":
    let original = readFile("tests" / helloWorldFile)
    defer:
      client.notify(
        "textDocument/didChange",
        %*{
          "textDocument": {"uri": helloWorldUri, "version": 99},
          "contentChanges": [{"text": original}],
        },
      )
      discard waitUntil(
        not readFile(ls.pathStorageLocation(helloWorldFile.fixturePath).string).contains("addedByDidChange")
      )

    client.notify(
      "textDocument/didChange",
      %*{
        "textDocument": {"uri": helloWorldUri, "version": 3},
        "contentChanges":
          [{"text": original & "\nproc addedByDidChange*() = discard\n"}],
      },
    )
    check waitUntil(
      readFile(ls.pathStorageLocation(helloWorldFile.fixturePath).string).contains("addedByDidChange")
    )

    let params = %*{"textDocument": {"uri": helloWorldUri}}
    let symbols = to(
      client.callTimeout("textDocument/documentSymbol", %params), seq[SymbolInformation]
    )
    check symbols.anyIt(it.name == "addedByDidChange")
    check not readFile("tests" / helloWorldFile).contains("addedByDidChange")

  test "the suite leaves the server in the state it started in":
    check ls.openFiles.len == 1
    check helloWorldFile.fixturePath in ls.openFiles
    check ls.projectFiles.len == 1

    let stash = ls.pathStorageLocation(helloWorldFile.fixturePath)
    if fileExists(stash.string):
      check readFile(stash.string).normalizeText ==
        readFile("tests" / helloWorldFile).normalizeText

suite "LSP messages before initialize":
  let cmdParams =
    CommandLineParams(mode: some lsp, transport: some socket, port: getNextFreePort())
  let ls = main(cmdParams)
  let client = newLspSocketClient()
  client.registerNotification(
    "window/showMessage", "window/workDoneProgress/create", "workspace/configuration",
    "extension/statusUpdate", "textDocument/publishDiagnostics", "$/progress",
  )
  waitFor client.connect("localhost", cmdParams.port)

  let
    helloWorldFile = "projects/hw/hw.nim"
    helloWorldUri = fixtureUri(helloWorldFile)

  suiteTeardown:
    waitFor ls.shutdownNimsuggest()

  test "requests are refused and notifications dropped until initialize":
    # Every route reads state that initialize sets: didOpen used to await a nil
    # nimsuggestInit, and extension/tasks used to segfault on a nil
    # lspInitializeParams.
    # client.notify sends an id, so write a real notification by hand.
    let didOpen = %*{
      "jsonrpc": "2.0",
      "method": "textDocument/didOpen",
      "params": %createDidOpenParams(helloWorldFile),
    }
    discard waitFor client.transport.write(wrapContentWithContentLength($didOpen))

    try:
      discard client.callTimeout("extension/tasks", newJObject())
      checkpoint "extension/tasks was answered before initialize"
      fail()
    except JsonRpcError as err:
      check "-32002" in err.msg

    discard waitFor client.initialize(
      %*{
        "processId": %getCurrentProcessId(),
        "rootUri": fixtureUri("projects/hw/"),
        "capabilities": {"window": {"workDoneProgress": false}},
      }
    )

    let status =
      to(client.callTimeout("extension/status", newJObject()), NimLangServerStatus)
    check status.version == LSPVersion
    check helloWorldFile.fixturePath notin ls.openFiles

suite "LSP socket transport":
  let cmdParams =
    CommandLineParams(mode: some lsp, transport: some socket, port: getNextFreePort())
  let ls = main(cmdParams)

  let clientA = newLspSocketClient()
  clientA.registerNotification(
    "window/showMessage", "window/workDoneProgress/create", "workspace/configuration",
    "extension/statusUpdate", "textDocument/publishDiagnostics", "$/progress",
  )
  waitFor clientA.connect("localhost", cmdParams.port)
  discard waitFor clientA.initialize(
    %*{
      "processId": %getCurrentProcessId(),
      "rootUri": fixtureUri("projects/hw/"),
      "capabilities": {"window": {"workDoneProgress": false}},
    }
  )

  suiteTeardown:
    waitFor ls.shutdownNimsuggest()

  test "the only client is answered":
    let status =
      to(clientA.callTimeout("extension/status", newJObject()), NimLangServerStatus)
    check status.version == LSPVersion

proc hasNullMember(node: JsonNode): bool =
  case node.kind
  of JObject:
    for _, value in node:
      if value.kind == JNull or value.hasNullMember:
        return true
  of JArray:
    for value in node:
      if value.kind == JNull or value.hasNullMember:
        return true
  else:
    discard
  false

suite "LSP messages leave unset members out":
  #Some clients choke on a null where an optional member is expected, e.g.
  #Neovim 0.12 (nim-lang/langserver#387), so whatever the server sends must
  #leave unset members out rather than write them as null. A whole result
  #may still be null, that is how "no result" is answered.
  let cmdParams =
    CommandLineParams(mode: some lsp, transport: some socket, port: getNextFreePort())
  let ls = main(cmdParams)
  let client = newLspSocketClient()
  client.registerNotification(
    "window/showMessage", "window/workDoneProgress/create", "workspace/configuration",
    "extension/statusUpdate", "textDocument/publishDiagnostics", "$/progress",
  )
  waitFor client.connect("localhost", cmdParams.port)

  #Called by hand rather than with `client.initialize`, which decodes the
  #result and so would hide what was actually sent
  let initializeResult = client.callTimeout(
    "initialize",
    %(
      %*{
        "processId": %getCurrentProcessId(),
        "rootUri": fixtureUri("projects/hw/"),
        "capabilities": {"window": {"workDoneProgress": false}},
      }
    ),
  )
  client.notify("initialized", newJObject())

  let
    helloWorldFile = "projects/hw/hw.nim"
    helloWorldUri = fixtureUri(helloWorldFile)
  client.openFile(helloWorldFile)
  client.notify(
    "textDocument/didSave",
    %*{
      "textDocument": {"uri": helloWorldUri}, "text": readFile("tests" / helloWorldFile)
    },
  )

  suiteTeardown:
    waitFor ls.shutdownNimsuggest()

  test "The initialize result":
    check initializeResult{"capabilities"}.kind == JObject
    check not initializeResult.hasNullMember

  test "A completion list":
    let items = client.callTimeout(
      "textDocument/completion",
      %*{"textDocument": {"uri": helloWorldUri}, "position": {"line": 3, "character": 2}},
    )
    check items.len > 0
    check not items.hasNullMember

  test "A hover":
    let hover =
      client.callTimeout("textDocument/hover", %positionParams(helloWorldUri, 1, 6))
    check hover.kind == JObject
    check not hover.hasNullMember

  test "Published diagnostics":
    proc hasAnyDiagnostic(json: JsonNode): bool {.gcsafe, raises: [CatchableError].} =
      {.cast(gcsafe).}:
        json{"uri"}.getStr == $helloWorldUri and json{"diagnostics"}.len > 0

    check waitFor client.waitForNotification(
      "textDocument/publishDiagnostics", hasAnyDiagnostic
    )
    for params in client.calls["textDocument/publishDiagnostics"]:
      check not params.hasNullMember

  test "Every notification and request sent to the client":
    for name, calls in client.calls:
      for params in calls:
        checkpoint name
        check not params.hasNullMember
