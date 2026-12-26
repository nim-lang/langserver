import ../nimlangserver
import std/strutils
import unittest2

suite "Command line help":
  test "The configuration options are listed":
    let help = configurationHelp()
    check:
      "nim.projectMapping" in help
      "nim.nimsuggestPath" in help
      "nim.useNimCheck" in help

  test "Only the configuration section is printed":
    let help = configurationHelp()
    check:
      "LSP configuration is supplied" in help
      "Project mapping example" notin help
      "## " notin help
