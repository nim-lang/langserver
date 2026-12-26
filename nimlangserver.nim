{.push raises: [], gcsafe.}

import
  std/[os, json, strutils, strformat],
  json_rpc/[servers/socketserver, private/jrpc_sys, jsonmarshal, rpcclient, router],
  chronicles,
  chronos,
  ./protocol/types,
  ./routes/[lsp, mcp],
  ./[ls, utils, lstransports2]

when defined(posix):
  import std/posix

proc registerMcpRoutes(srv: RpcServer, ls: LanguageServer) =
  # Routes
  srv.register(
    "initialize", wrapRpc(partial(mcp.initialize, (ls: ls, onExit: ls.onExit)))
  )

  srv.register("tools/list", wrapRpc(partial(mcp.listTools, ls)))
  srv.register("tools/call", wrapRpc(partial(mcp.callTool, ls)))

  # Notifications
  srv.register("notifications/initialized", wrapRpc(partial(mcp.initialized, ls)))

proc registerLspRoutes(srv: RpcServer, ls: LanguageServer) =
  srv.register(
    "initialize", wrapRpc(partial(lsp.initialize, (ls: ls, onExit: ls.onExit)))
  ) #use from ls
  srv.register("textDocument/completion", wrapRpc(partial(lsp.completion, ls)))
  srv.register("textDocument/definition", wrapRpc(partial(lsp.definition, ls)))
  srv.register("textDocument/declaration", wrapRpc(partial(lsp.declaration, ls)))
  srv.register("textDocument/typeDefinition", wrapRpc(partial(lsp.typeDefinition, ls)))
  srv.register("textDocument/documentSymbol", wrapRpc(partial(lsp.documentSymbols, ls)))
  srv.register("textDocument/hover", wrapRpc(partial(lsp.hover, ls)))
  srv.register("textDocument/references", wrapRpc(partial(lsp.references, ls)))
  srv.register("textDocument/codeAction", wrapRpc(partial(lsp.codeAction, ls)))
  srv.register("textDocument/prepareRename", wrapRpc(partial(lsp.prepareRename, ls)))
  srv.register("textDocument/rename", wrapRpc(partial(lsp.rename, ls)))
  srv.register("textDocument/inlayHint", wrapRpc(partial(lsp.inlayHint, ls)))
  srv.register("textDocument/signatureHelp", wrapRpc(partial(lsp.signatureHelp, ls)))
  srv.register("textDocument/formatting", wrapRpc(partial(lsp.formatting, ls)))
  srv.register("workspace/executeCommand", wrapRpc(partial(lsp.executeCommand, ls)))
  srv.register("workspace/symbol", wrapRpc(partial(lsp.workspaceSymbol, ls)))
  srv.register(
    "textDocument/documentHighlight", wrapRpc(partial(lsp.documentHighlight, ls))
  )
  srv.register("shutdown", wrapRpc(partial(lsp.shutdown, ls)))
  srv.register("exit", wrapRpc(partial(lsp.exit, (ls: ls, onExit: ls.onExit))))
  #Extension
  srv.register("extension/macroExpand", wrapRpc(partial(lsp.expand, ls)))
  srv.register("extension/status", wrapRpc(partial(lsp.status, ls)))
  srv.register(
    "extension/capabilities", wrapRpc(partial(lsp.extensionCapabilities, ls))
  )
  srv.register("extension/suggest", wrapRpc(partial(lsp.extensionSuggest, ls)))
  srv.register("extension/tasks", wrapRpc(partial(lsp.tasks, ls)))
  srv.register("extension/runTask", wrapRpc(partial(lsp.runTask, ls)))
  srv.register("extension/listTests", wrapRpc(partial(lsp.listTests, ls)))
  srv.register("extension/runTests", wrapRpc(partial(lsp.runTests, ls)))
  srv.register("extension/cancelTest", wrapRpc(partial(lsp.cancelTest, ls)))
  #Notifications
  srv.register("$/cancelRequest", wrapRpc(partial(lsp.cancelRequest, ls)))
  srv.register("initialized", wrapRpc(partial(lsp.initialized, ls)))
  srv.register("textDocument/didOpen", wrapRpc(partial(lsp.didOpen, ls)))
  srv.register("textDocument/didSave", wrapRpc(partial(lsp.didSave, ls)))
  srv.register("textDocument/didClose", wrapRpc(partial(lsp.didClose, ls)))
  srv.register(
    "workspace/didChangeConfiguration", wrapRpc(partial(lsp.didChangeConfiguration, ls))
  )
  srv.register(
    "workspace/didChangeWatchedFiles", wrapRpc(partial(lsp.didChangeWatchedFiles, ls))
  )
  srv.register(
    "workspace/didChangeWorkspaceFolders",
    wrapRpc(partial(lsp.didChangeWorkspaceFolders, ls)),
  )
  srv.register("textDocument/didChange", wrapRpc(partial(lsp.didChange, ls)))
  srv.register(
    "textDocument/willSaveWaitUntil", wrapRpc(partial(lsp.willSaveWaitUntil, ls))
  )
  srv.register("$/setTrace", wrapRpc(partial(lsp.setTrace, ls)))

func configurationSection(md: string): string =
  ## The text under the `## Configuration` heading of the LSP docs, up to the
  ## next heading. Empty if the heading is missing.
  const heading = "\n## Configuration\n"
  let start = md.find(heading)
  if start < 0:
    return ""
  let body = md[start + heading.len .. ^1]
  let stop = body.find("\n##")
  if stop < 0:
    body
  else:
    body[0 ..< stop]

func formatForConsole(md: string): string =
  var inCodeBlock = false
  result = ""
  for line in md.splitLines():
    if line.startsWith("```"):
      inCodeBlock = not inCodeBlock
      continue

    var cleaned = line
    if not inCodeBlock:
      cleaned = cleaned.multiReplace([("`", ""), ("\\", "")])

    if cleaned.len > 0:
      result.add(cleaned & "\n")

  result = result.strip()

const lspDocs = staticRead("book/src/lsp.md")
static:
  doAssert configurationSection(lspDocs).len > 0,
    "book/src/lsp.md needs a `## Configuration` section: `--help` prints it"

proc configurationHelp*(): string =
  ## The configuration options, as listed by `--help`.
  formatForConsole(configurationSection(lspDocs))

proc showHelp() =
  echo "nimlangserver: The Nim Language Server"
  echo "Version: ", LSPVersion
  echo ""
  echo "Options:"
  echo "  --help, -h               Show this help message"
  echo "  --version, -v            Show version information"
  echo "  --lsp                    Run in LSP server mode (default)"
  echo "  --mcp                    Run in MCP server mode"
  echo "  --stdio                  Use stdio transport (default)"
  echo "  --socket                 Use socket transport"
  echo "  --port=<port>            Port to use for socket transport"
  echo ""
  echo "CONFIGURATION OPTIONS"
  echo configurationHelp()
  quit(0)

proc handleParams(): CommandLineParams {.raises: [IOError, OSError, ValueError].} =
  if paramCount() > 0 and paramStr(1) in ["-v", "--version"]:
    echo LSPVersion
    quit()
  var i = 1
  while i <= paramCount():
    var param = paramStr(i)
    if param == "--lsp":
      result.mode = some ServerMode.lsp
    if param == "--mcp":
      result.mode = some ServerMode.mcp
    if param == "--stdio":
      result.transport = some TransportMode.stdio
    if param == "--socket":
      result.transport = some TransportMode.socket
    if param.startsWith "--port":
      let port = param.substr(7)
      try:
        result.port = Port(parseInt(port))
      except ValueError:
        error "Invalid port ", port = port
        quit(1)
    if param in ["help", "--help", "-h"]:
      showHelp()
    inc i
  if result.mode.isNone:
    result.mode = some ServerMode.lsp
  if result.transport.isNone:
    result.transport = some TransportMode.stdio
  if result.transport.get == socket:
    if result.port == default(Port):
      result.port = getNextFreePort()
    echo &"port={result.port}"

proc registerRoutes*(ls: LanguageServer) =
  case ls.serverMode
  of lsp:
    ls.srv.registerLspRoutes(ls)
  of mcp:
    ls.srv.registerMcpRoutes(ls)

proc tickLs*(ls: LanguageServer, time = 1.seconds) {.async: (raises: []).} =
  await ls.tick()
  try:
    await sleepAsync(time)
  except CancelledError:
    return
  await ls.tickLs()

proc main*(
    cmdLineParams: CommandLineParams
): LanguageServer {.
    raises: [OSError, IOError, ResourceExhaustedError, JsonRpcError, CancelledError]
.} =
  debug "Starting nimlangserver", version = LSPVersion, params = cmdLineParams
  result = initLs(cmdLineParams, ensureStorageDir())
  result.initServer()
  result.registerRoutes()
  result.startServer(cmdLineParams.port)

when defined(posix):
  proc waitExitSignal() {.async: (raises: [AsyncError, CancelledError]).} =
    await waitSignal(SIGINT) or waitSignal(SIGTERM) or waitSignal(SIGHUP) or
      waitSignal(SIGQUIT)

when isMainModule:
  try:
    let ls = main(handleParams())
    asyncSpawn ls.tickLs()

    let served = ls.serve()
    try:
      when defined(posix):
        waitFor served or waitExitSignal()
      else:
        waitFor served
    finally:
      waitFor ls.shutdownNimsuggest()
    if not served.finished:
      quit(1)
  except Exception as e:
    error "Error in main"
    writeStackTrace e
    quit(1)
