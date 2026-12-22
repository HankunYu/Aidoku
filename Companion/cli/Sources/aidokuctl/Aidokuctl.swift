import ArgumentParser

@main
struct Aidokuctl: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "aidokuctl",
        abstract: "Look through your Aidoku library and sources, and add or remove manga.",
        discussion: """
            Manga are identified as <source>/<key>, as printed in the "id" field. Output is JSON.
            Changes are queued on the relay and applied the next time Aidoku is opened on the phone.
            Adult sources and titles are left out unless --nsfw is given.
            """,
        subcommands: [
            StatusCommand.self, LibraryCommand.self, CategoriesCommand.self, HistoryCommand.self,
            SourcesCommand.self, SearchCommand.self, ListsCommand.self, FiltersCommand.self, BrowseCommand.self, InfoCommand.self,
            ResumeCommand.self,
            AddCommand.self, RemoveCommand.self, QueueCommand.self, CancelCommand.self,
            ConfigureCommand.self, PairCommand.self
        ]
    )
}

struct OutputOptions: ParsableArguments {
    @Flag(help: "Indent the JSON output.")
    var pretty = false
}

struct NetworkOptions: ParsableArguments {
    @Flag(help: "Ask the site again instead of using answers from the last hour.")
    var refresh = false
}

struct ContentOptions: ParsableArguments {
    @Flag(help: "Include adult sources and titles.")
    var nsfw = false
}
