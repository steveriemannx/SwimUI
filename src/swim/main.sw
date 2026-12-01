// main.sw -- the self-hosted Swim compiler entry point.
//
// Builds the Stage 1 compiler:
//
//     ./bin/Swim build src/swim/main.sw -o build/stage1/swim
//
// `commandLineArguments()` includes the program path in slot 0, so drop it
// before dispatching.
import cli

@main
struct SwimMain {
    static func main() {
        let argv = commandLineArguments()
        var rest: [String] = []
        if argv.count > 1 {
            rest = argv[1..<argv.count]
        }
        let status = cli_main(rest)
        exit(status)
    }
}
