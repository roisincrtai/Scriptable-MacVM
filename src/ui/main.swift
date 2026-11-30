import Foundation

// One binary, two front ends:
//   MacVM.app (or the binary with no command)  -> SwiftUI app for humans
//   binary with a command (`… exec test -- ls`) -> CLI for scripts and agents
//
// Arguments starting with "-" alone (e.g. -NSDocumentRevisionsDebugMode
// from Xcode, -psn_… from old LaunchServices) still mean "open the app",
// except -h / --help.
// A peer that closes a socket must cost an EPIPE error, not the process.
signal(SIGPIPE, SIG_IGN)

let arguments = Array(CommandLine.arguments.dropFirst())
if let first = arguments.first, !first.hasPrefix("-") || first == "-h" || first == "--help" {
    CLI.main(arguments)
} else {
    MacVMApp.main()
}
