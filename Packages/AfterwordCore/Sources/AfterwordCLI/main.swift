import AfterwordCore
import Foundation

@main
struct AfterwordCLIMain {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        let output = await AfterwordCLI.run(arguments: args)
        if !output.stdout.isEmpty {
            FileHandle.standardOutput.write(Data(output.stdout.utf8))
        }
        if !output.stderr.isEmpty {
            FileHandle.standardError.write(Data(output.stderr.utf8))
        }
        exit(output.exitCode)
    }
}
