## Direct exports of a small set of standard modules from the build toolchain.
import std/[algorithm, compilesettings, macros, os, sets, strutils]

type ExportedName* = tuple[module, name, category, key: string]

func nimKey*(name: string): string =
  ## Preserves the first letter and folds ASCII case and underscores after it.
  if name.len > 0:
    result.add name[0]
    for i in 1 ..< name.len:
      if name[i] != '_':
        result.add name[i].toLowerAscii

proc record(
    entries: var seq[ExportedName], module: string, n: NimNode, category: string
) {.compileTime.} =
  let ident =
    if n.kind == nnkPragmaExpr:
      n[0]
    else:
      n
  if ident.kind != nnkPostfix or not ident[0].eqIdent("*"):
    return
  let base = ident[1]
  if base.kind notin {nnkIdent, nnkAccQuoted}:
    return
  let name = base.repr.strip(chars = {'\x60'})
  if name.len == 0 or name[0] notin Letters or not name.validIdentifier:
    return
  let key = nimKey(name)
  for entry in entries:
    if entry.module == module and entry.key == key:
      return
  entries.add (module, name, category, key)

macro buildIndex(): untyped =
  # Parsing the declaration tree avoids matches in comments and runnableExamples.
  # Skip conditional declarations and re-exports until we can resolve them.
  var entries: seq[ExportedName]
  for part in [
    "json", "strutils", "collections/sequtils", "options", "collections/tables"
  ]:
    let module = "std/" & part.split('/')[^1]
    let source =
      staticRead(querySetting(SingleValueSetting.libPath) & "/pure/" & part & ".nim")
    for n in parseStmt(source):
      case n.kind
      of nnkProcDef, nnkFuncDef, nnkMethodDef, nnkConverterDef:
        entries.record(module, n[0], "proc")
      of nnkIteratorDef:
        entries.record(module, n[0], "iterator")
      of nnkMacroDef, nnkTemplateDef:
        entries.record(module, n[0], "template")
      of nnkTypeSection, nnkConstSection, nnkVarSection, nnkLetSection:
        for decl in n:
          if decl.kind in {nnkTypeDef, nnkConstDef, nnkIdentDefs}:
            entries.record(
              module, decl[0], if n.kind == nnkTypeSection: "type" else: "value"
            )
      else:
        discard
  entries.sort(
    proc(a, b: ExportedName): int =
      cmp((a.module, a.key), (b.module, b.key))
  )
  result = newLit(entries)

const stdExports* = buildIndex()
const buildLib = querySetting(SingleValueSetting.libPath)

func modulesFor*(name: string, entries: openArray[ExportedName] = stdExports): seq[string] =
  ## Returns one candidate per module even when a symbol has overloads.
  let key = nimKey(name)
  for entry in entries:
    if entry.key == key:
      result.add entry.module

type ImportCatalog* = object
  compiler, current: string
  standard, entries: seq[ExportedName]

proc invalidate*(catalog: var ImportCatalog) =
  catalog.current = ""

proc readExports(entries: var seq[ExportedName], file, module: string) {.raises: [].} =
  # Only direct, unconditional top-level declarations. Never execute project
  # code, follow includes, or evaluate .nims files to discover exports.
  try:
    if getFileSize(file) > 1024 * 1024:
      return
    let source = readFile(file)
    var section = ""
    var indent = 0
    var multiline = ""
    var names = initHashSet[string]()
    for raw in source.splitLines:
      let s = raw.strip
      if multiline.len > 0:
        if multiline in raw:
          multiline = ""
        continue
      if s.startsWith("#[") or s.startsWith("##["):
        let close = if s.startsWith("##["): "]##" else: "]#"
        if close notin raw:
          multiline = close
        continue
      if s.len == 0 or s[0] == '#':
        continue
      if raw.count("\"\"\"") mod 2 == 1:
        multiline = "\"\"\""
      var decl = s
      var category = section
      if raw[0] notin Whitespace:
        section = ""
        indent = 0
        let endWord = s.find(Whitespace)
        let keyword = if endWord < 0: s else: s[0 ..< endWord]
        case keyword
        of "proc", "method", "func", "converter": category = "proc"
        of "iterator", "template", "macro": category = keyword
        of "type", "const", "let", "var":
          category = if keyword == "type": "type" else: "value"
          if endWord < 0:
            section = category
        else: continue
        if endWord < 0: continue
        decl = s[endWord .. ^1].strip
      elif section.len == 0:
        continue
      else:
        let spaces = raw.len - raw.strip(leading = true, trailing = false).len
        if indent == 0: indent = spaces
        if indent != spaces: continue
      let star = decl.find('*')
      if star <= 0: continue
      let name = decl[0 ..< star].strip(chars = {'\x60'})
      if not name.validIdentifier or name[0] notin Letters: continue
      let key = nimKey(name)
      if not names.containsOrIncl(key):
        entries.add (module, name, category, key)
  except OSError, IOError:
    discard

proc scan(entries: var seq[ExportedName], dir, prefix, exclude: string,
          remaining: var int, depth: int, skipCore = false) {.raises: [].} =
  try:
    for kind, file in walkDir(dir):
      if remaining <= 0: return
      let parts = file.splitFile
      if kind == pcDir and depth > 0:
        let name = file.lastPathPart
        if name.validIdentifier and name notin ["tests", "nimcache", "nimbledeps", "vendor",
            "examples", "build", "out", "private"]:
          entries.scan(file, prefix & name & "/", exclude, remaining, depth - 1)
      elif kind == pcFile and parts.ext == ".nim" and parts.name.validIdentifier and
          file != exclude and not (skipCore and parts.name in
            ["json", "strutils", "sequtils", "options", "tables"]):
        dec remaining
        entries.readExports(file, prefix & parts.name)
  except OSError:
    discard

proc exportsFor*(catalog: var ImportCatalog, file, executable, version,
                 pathsFile: string): seq[ExportedName] {.raises: [].} =
  let compiler = executable & ":" & version
  if catalog.compiler != compiler:
    catalog.compiler = compiler
    catalog.invalidate()
    catalog.standard = @[]
    let same = version.startsWith("Nim Compiler Version " & NimVersion & " ")
    var lib = executable.parentDir.parentDir / "lib"
    if not fileExists(lib / "system.nim") and same:
      lib = buildLib
    let built = same and lib == buildLib
    if built:
      for entry in stdExports: catalog.standard.add entry
    var remaining = 512
    for sub in ["pure", "pure/collections", "pure/concurrency", "std"]:
      catalog.standard.scan(lib / sub, "std/", "", remaining, 0, built)
  if catalog.current != file:
    catalog.current = file
    catalog.entries = catalog.standard
    let dir = file.parentDir
    var remaining = 512
    catalog.entries.scan(dir, "", file, remaining, 4)
    let paths = if pathsFile.len > 0: pathsFile else: dir / "nimble.paths"
    if fileExists(paths):
      try:
        var roots = initHashSet[string]()
        for line in lines(paths):
          if not line.startsWith("--path:\"") or not line.endsWith("\""): continue
          let path = line[8 ..< line.high].replace("\\\\", "\\")
          if not path.isAbsolute or path.startsWith("\\\\") or path.startsWith("//") or
              path == dir or path.isRootDir or roots.containsOrIncl(path): continue
          catalog.entries.scan(path, "", file, remaining, 2)
          if remaining <= 0 or roots.len >= 64: break
      except IOError, OSError:
        discard
    catalog.entries.sort(proc(a,b: ExportedName): int = cmp((a.module, a.key), (b.module, b.key)))
  result = catalog.entries

when isMainModule:
  for entry in stdExports:
    echo entry.module, "\t", entry.category, "\t", entry.name
