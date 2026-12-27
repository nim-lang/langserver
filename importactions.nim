## Non-mutating code actions for unresolved standard-library names.
{.push raises: [], gcsafe.}

import std/[options, sets, strutils, tables]
import ./[importindex, utils]
import ./protocol/types

func importLine(lines: seq[string], module: string): int =
  # Preserve module documentation and file directives. Never split an existing
  # import group or try to rewrite conditional imports.
  var header = true
  var closing = ""
  let short = module.split('/')[^1]
  for i, raw in lines:
    let line = raw.strip
    if closing.len > 0:
      if closing in line:
        if not line.endsWith(closing):
          return -1
        closing = ""
      elif "#[" in line:
        return -1
      if header:
        result = i + 1
      continue
    if line.startsWith("##[") or line.startsWith("#["):
      closing = if line.startsWith("##["): "]##" else: "]#"
      if closing in line:
        if not line.endsWith(closing):
          return -1
        closing = ""
      if header:
        result = i + 1
      continue
    if line.len == 0 or line.startsWith("#"):
      if header:
        result = i + 1
      continue
    header = false
    let code = line.split('#', 1)[0].strip
    let words = code.splitWhitespace()
    if words.len == 0:
      continue
    if words[0] in ["from", "include", "export"]:
      return -1
    if words[0] != "import":
      if "import" in words:
        return -1
      continue
    if raw[0] in Whitespace or words.len < 2 or "as" in words or "except" in words or
        code.endsWith(",") or code.count('[') != code.count(']') or
        code.find({'\'', '"', ';', '\x60'}) >= 0:
      return -1
    for token in code.split(Whitespace + {'[', ']', ',', '/'}):
      if nimKey(token) == nimKey(short):
        return -1
  if closing.len > 0 or result >= lines.len:
    return -1

func importEdit(lines: seq[string], module, eol: string): Option[TextEdit] =
  let at = importLine(lines, module)
  if at < 0:
    return
  let loc = Position(line: at.uinteger, character: 0.uinteger)
  some TextEdit(range: Range(start: loc, `end`: loc), newText: "import " & module & eol)

func inCode(lines: seq[string], row, col: int): bool =
  # Track nested comments and triple strings across lines. Ordinary strings,
  # character literals, quoted names and line comments end on the same line.
  var depth = 0
  var triple = false
  for n in 0 .. row:
    let s = lines[n]
    var i = 0
    var quote = '\0'
    let stop = if n == row: col else: s.len
    while i < stop:
      if depth > 0:
        if s.continuesWith("#[", i):
          inc depth
          inc i
        elif s.continuesWith("]#", i):
          dec depth
          inc i
      elif triple:
        if s.continuesWith("\"\"\"", i):
          triple = false
          i += 2
      elif quote != '\0':
        if s[i] == '\\':
          inc i
        elif s[i] == quote:
          quote = '\0'
      elif s.continuesWith("#[", i):
        inc depth
        inc i
      elif s[i] == '#':
        if n == row:
          return false
        break
      elif s.continuesWith("\"\"\"", i):
        triple = true
        i += 2
      elif s[i] in {'"', '\'', '\x60'}:
        quote = s[i]
      inc i
    if n == row:
      return depth == 0 and not triple and quote == '\0'

proc addImportCompletions*(
    items: var seq[CompletionItem], text: string, pos: Position, col: int,
    entries: openArray[ExportedName]
) =
  if col <= 0:
    return
  let lines = text.splitLines()
  let row = pos.line.int
  if row notin 0 ..< lines.len:
    return
  let line = lines[row]
  if col > line.len or (col < line.len and line[col] in IdentChars):
    return
  var first = col
  while first > 0 and line[first - 1] in IdentChars:
    dec first
  if first == col or line[first] notin Letters or
      (first > 0 and line[first - 1] in {'\x80'..'\xff'}):
    return
  let before = line[0 ..< first].strip
  let words = before.splitWhitespace()
  if before.endsWith(".") or (words.len > 0 and
      (words[0] in ["import", "from", "include", "export"] or
       words[^1] in ["proc", "func", "iterator", "method", "template", "macro",
                     "converter", "var", "type", "let", "const", "as"])) or
      not inCode(lines, row, first):
    return
  let prefix = nimKey(line[first ..< col])
  if pos.character.int < col - first:
    return
  let start = Position(line: pos.line, character: (pos.character.int - col + first).uinteger)
  let eol = if "\r\n" in text: "\r\n" else: "\n"
  var available = initHashSet[string]()
  for item in items:
    if item.detail.get("") != "Error Type":
      available.incl nimKey(item.label)
  var edits = initTable[string, Option[TextEdit]]()
  for entry in entries:
    if not entry.key.startsWith(prefix) or entry.key in available:
      continue
    if entry.module notin edits:
      edits[entry.module] = importEdit(lines, entry.module, eol)
    let extra = edits.getOrDefault(entry.module)
    if extra.isNone:
      continue
    let kind = case entry.category
      of "type": 7
      of "value": 6
      else: 3
    var replacement = TextEdit(range: Range(start: start, `end`: pos), newText: entry.name)
    var candidate = CompletionItem(
      label: entry.name, kind: some kind, detail: some entry.module,
      labelDetails: some CompletionItemLabelDetails(description: entry.module),
      sortText: some("~" & entry.key & ":" & entry.module), filterText: some entry.name,
    )
    if extra.get.range.start.line.int == row and start.character.int == 0:
      # LSP forbids an additional insertion at the start of the main edit.
      replacement.newText = extra.get.newText & replacement.newText
    else:
      candidate.additionalTextEdits = some @[extra.get]
    candidate.textEdit = some replacement
    items.add candidate

func missingName(d: Diagnostic, line: string, cursor: int): string =
  if d.message.kind != dmStr or d.severity.get(1) != 1:
    return
  let message = d.message.str
  for prefix in ["undeclared identifier: '", "attempting to call undeclared routine: '"]:
    if not message.startsWith(prefix):
      continue
    let stop = message.find('\'', prefix.len)
    if stop <= prefix.len:
      return
    let name = message[prefix.len ..< stop]
    if not name.validIdentifier:
      return
    let first = d.range.start.character.int
    if cursor < first or cursor > first + name.len:
      return
    let start = line.createUTFMapping().utf16to8(first)
    let last = start + name.len
    if start < 0 or last > line.len or line[start ..< last] != name:
      return
    if start > 0 and line[start - 1] in IdentChars + {'.'}:
      return
    if last < line.len and line[last] in IdentChars:
      return
    return name

proc importActions*(
    text: string,
    version: int,
    diagnostics: seq[Diagnostic],
    params: CodeActionParams,
    versioned: bool,
    entries: openArray[ExportedName] = stdExports,
): seq[CodeAction] =
  ## Uses server diagnostics for the current buffer. The client may omit messages.
  if diagnostics.len == 0:
    return
  let pos = params.range.start
  let lines = text.splitLines()
  if pos.line.int notin 0 ..< lines.len:
    return
  for d in diagnostics:
    if d.range.start.line.int != pos.line.int:
      continue
    let name = missingName(d, lines[pos.line.int], pos.character.int)
    if name.len == 0:
      continue
    for module in modulesFor(name, entries):
      let eol = if "\r\n" in text: "\r\n" else: "\n"
      let insertion = importEdit(lines, module, eol)
      if insertion.isNone:
        continue
      let change = insertion.get
      let uri = params.textDocument.uri
      var edit: WorkspaceEdit
      if versioned:
        let doc = VersionedTextDocumentIdentifier(uri: uri, version: version)
        edit.documentChanges =
          some @[TextDocumentEdit(textDocument: doc, edits: @[change])]
      else:
        edit.changes = some {uri: @[change]}.toTable
      result.add CodeAction(
        title: "Add import " & module & " (" & name & ")",
        kind: some "quickfix",
        edit: some edit,
      )
    return
