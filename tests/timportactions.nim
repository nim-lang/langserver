import std/[options, strutils, tables, sequtils]
import unittest2
import ../[importactions, importindex, utils]
import ../protocol/types

let sampleUri = DocumentUri("file:///sample.nim")

proc fixes(text, symbol: string, versioned = false): seq[CodeAction] =
  let prefix = text[0 ..< text.rfind(symbol)]
  let pos = Position(
    line: prefix.count('\n').uinteger,
    character: prefix.splitLines()[^1].utf16Len.uinteger,
  )
  let spot = Range(start: pos, `end`: pos)
  let params = CodeActionParams(
    textDocument: TextDocumentIdentifier(uri: sampleUri),
    range: spot,
    context: CodeActionContext(diagnostics: @[]),
  )
  let diag = Diagnostic(
    range: spot,
    severity: some 1,
    message:
      DiagnosticMessage(kind: dmStr, str: "undeclared identifier: '" & symbol & "'"),
  )
  importActions(text, 17, @[diag], params, versioned)

suite "Standard library import actions":
  test "exports, overloads and Nim spelling":
    check modulesFor("parse_Json") == @["std/json"]
    check modulesFor("ParseJson").len == 0
    check modulesFor("JsonNode") == @["std/json"]
    check modulesFor("toSeq") == @["std/sequtils"]
    check modulesFor("split") == @["std/strutils"]
    check modulesFor("unknownUnexportedName").len == 0

  test "two modules offer separate actions without picking an overload":
    let actions = fixes("echo count(items, 2)", "count")
    check actions.mapIt(it.edit.get.changes.get[sampleUri][0].newText) ==
      @["import std/sequtils\n", "import std/strutils\n"]

  test "keep documentation, comments, grouped imports and CRLF":
    let text = "## Header\r\n# Note\r\nimport std/[os, strutils]\r\nlet n: JsonNode\r\n"
    let change = fixes(text, "JsonNode")[0].edit.get.changes.get[sampleUri][0]
    check change.range.start.line.int == 2
    check change.range.end.line.int == 2
    check change.newText == "import std/json\r\n"

  test "multi-line module documentation stays first":
    let change = fixes("##[\nDoc\n]##\nlet n: JsonNode", "JsonNode")[0]
    check change.edit.get.changes.get[sampleUri][0].range.start.line.int == 3

  test "skip duplicates and ambiguous scope":
    for prefix in [
      "import std/json", "import json", "import std/[json, os]", "import std/json as j",
      "from std/json import JsonNode", "export json",
      "import std/json except parseJson", "when defined(x):\n  import std/json",
      "import std/[\n  os, json\n]", "include helpers",
    ]:
      check fixes(prefix & "\ndiscard parseJson(\"{}\")", "parseJson").len == 0
    check fixes("node.parseJson()", "parseJson").len == 0

  test "versioned edit and a UTF-16 position":
    let action = fixes("echo \"ёж 🐈\", parseJson(\"{}\")", "parseJson", true)[0]
    let edit = action.edit.get
    check edit.changes.isNone
    check edit.documentChanges.get[0].textDocument.version == 17
    check edit.documentChanges.get[0].edits[0].newText == "import std/json\n"
    check LspJson.encode(action).contains("\"documentChanges\"")
    check LspJson.encode(action).contains("\"version\":17")

  test "ignore stale diagnostics and a cursor outside the symbol":
    let namePos = Position(line: 0.uinteger, character: 5.uinteger)
    let diag = Diagnostic(
      range: Range(start: namePos),
      severity: some 1,
      message: DiagnosticMessage(kind: dmStr, str: "undeclared identifier: 'parseJson'"),
    )
    var req = CodeActionParams(range: Range(start: namePos))
    check importActions("echo parseJson", 8, @[], req, true).len == 0
    check importActions("echo parseOther", 8, @[diag], req, true).len == 0
    check importActions("echo parseJsonExtra", 8, @[diag], req, true).len == 0
    req.range.start.character = 0.uinteger
    check importActions("echo parseJson", 8, @[diag], req, true).len == 0

proc completeAtEnd(text: string, existing: seq[CompletionItem] = @[]): seq[CompletionItem] =
  let line = text.splitLines()[^1]
  let pos = Position(line: text.count('\n').uinteger, character: line.utf16Len.uinteger)
  result = existing
  result.addImportCompletions(text, pos, line.len, stdExports)

suite "Auto-import completion":
  test "selecting a name supplies both edits, preserving UTF-16 offsets and CRLF":
    let prefix = "echo \"🐈\", "
    let choices = completeAtEnd("## Demo\r\n" & prefix & "parse_Js")
    let matches = choices.filterIt(it.label == "parseJson" and it.detail == some "std/json")
    require matches.len == 1
    let item = matches[0]
    check item.textEdit.get.newText == "parseJson"
    check item.textEdit.get.range.start.character.int == prefix.utf16Len
    check item.textEdit.get.range.end.character.int == prefix.utf16Len + 8
    let edits = item.additionalTextEdits.get
    require edits.len == 1
    check edits[0].range.start.line.int == 1
    check edits[0].range.start.character.int == 0
    check edits[0].newText == "import std/json\r\n"
    check LspJson.encode(item).contains("\"additionalTextEdits\"")

  test "merge the import when it would overlap the identifier":
    let item = completeAtEnd("parseJs").filterIt(it.label == "parseJson")[0]
    check item.textEdit.get.newText == "import std/json\nparseJson"
    check item.additionalTextEdits.isNone

  test "skip comments, literals, declarations, member access and existing imports":
    for text in ["# parseJs", "#[\nparseJs", "echo \"parseJs", "proc parseJs",
                 "node.parseJs", "import parseJs", "import std/[json, os]\necho parseJs"]:
      check completeAtEnd(text).len == 0

  test "keep available names first and distinguish modules with the same export":
    let local = CompletionItem(label: "parseJson")
    let items = completeAtEnd("echo parseJs", @[local])
    check items[0].label == "parseJson"
    check items[0].textEdit.isNone
    check items.countIt(it.label == "parseJson") == 1
    let alternatives = completeAtEnd("echo coun").filterIt(it.label == "count")
    check alternatives.mapIt(it.detail.get) == @["std/sequtils", "std/strutils"]
