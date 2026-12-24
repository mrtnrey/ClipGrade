import Foundation

// Writing to a closed encoder pipe must report EPIPE, not kill the app.
signal(SIGPIPE, SIG_IGN)

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == "--selftest" {
    Task.detached { exit(await SelfTest.run(Array(arguments.dropFirst()))) }
    dispatchMain()     // the job queue runs on the main actor
}

ClipGradeApp.main()
