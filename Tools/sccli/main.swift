import Foundation

let usage = """
usage: sccli <command> [args]
  list                         includes displays disconnected by Screen Commander
  disable <id|uuid|name>       disconnect a display in macOS (arrangement persisted)
  enable <id|uuid|name> [--no-input]
                               reconnect, switch to Mac input (DDC), restore arrangement
  reconnect-all [--no-input]   reconnect every persisted display
  modes <id|uuid|name>         list display modes (* = current)
  set-mode <id|uuid|name> <mode-id>
  toggle-test <id|uuid|name> [--seconds N] [--ddc-probe]
                               disable, verify, re-enable (no input switch)
  ddc get|set <display> <vcp> [value]
  watch <display> [interval]   poll VCP 0x60 and print changes
"""

let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else {
    print(usage)
    exit(64)
}
let rest = Array(args.dropFirst())

let status: Int32
switch command {
case "list": status = runList(rest)
case "disable": status = runDisable(rest)
case "enable": status = runEnable(rest)
case "reconnect-all": status = runReconnectAll(rest)
case "modes": status = runModes(rest)
case "set-mode": status = runSetMode(rest)
case "toggle-test": status = runToggleTest(rest)
case "ddc": status = runDDC(rest)
case "watch": status = runWatch(rest)
case "help", "-h", "--help":
    print(usage)
    status = 0
default:
    FileHandle.standardError.write(Data("unknown command: \(command)\n\(usage)\n".utf8))
    status = 64
}
exit(status)
