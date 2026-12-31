import BootUSBCore
import Foundation

// bootusb-writer <job folder> <token>
// Started by the app for one job: directly for test images, through the macOS administrator dialog for real
// drives. It opens no port and reads nothing but its job file, the image and the drives it re-checks itself.
let args = CommandLine.arguments
guard args.count == 3 else {
    FileHandle.standardError.write(Data("usage: \(args.first ?? "writer") <job folder> <token>\n".utf8))
    exit(64)
}
exit(WriterRun.run(folder: JobFolder(URL(fileURLWithPath: args[1])), token: args[2]))
