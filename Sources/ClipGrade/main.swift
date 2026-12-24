import Foundation

// Writing to a closed encoder pipe must report EPIPE, not kill the app.
signal(SIGPIPE, SIG_IGN)

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == "--selftest" {
    let sem = DispatchSemaphore(value: 0)
    var status: Int32 = 0
    Task.detached {
        status = await SelfTest.run(Array(arguments.dropFirst()))
        sem.signal()
    }
    sem.wait()
    exit(status)
}

ClipGradeApp.main()
