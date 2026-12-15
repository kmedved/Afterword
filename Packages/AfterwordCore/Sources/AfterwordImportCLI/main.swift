import AfterwordCore
import Foundation

#if os(macOS)
let output = await AfterwordImportCLI.run(arguments: Array(CommandLine.arguments.dropFirst()))
if !output.stdout.isEmpty {
    FileHandle.standardOutput.write(Data(output.stdout.utf8))
}
if !output.stderr.isEmpty {
    FileHandle.standardError.write(Data(output.stderr.utf8))
}
exit(output.exitCode)
#else
FileHandle.standardError.write(Data("afterword-import runs on macOS only.\n".utf8))
exit(2)
#endif
