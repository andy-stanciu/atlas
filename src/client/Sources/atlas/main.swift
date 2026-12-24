import Foundation

if CommandLine.arguments.contains("--test") {
    Task {
        let code = await RegressionTests.run()
        exit(code)
    }

    dispatchMain()
} else {
    do {
        let runtime = AtlasRuntime()
        try await runtime.start()
        while true {
            try await Task.sleep(nanoseconds: UInt64.max)
        }
    } catch {
        fputs(
            "Could not start Atlas: \(error.localizedDescription)\n",
            stderr
        )
        exit(1)
    }
}
