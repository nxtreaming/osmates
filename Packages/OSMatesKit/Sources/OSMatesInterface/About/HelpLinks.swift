import Foundation

// Help > OSMates Help, in the app and in each machine's window: the guide osmates.com publishes from osmates/docs.
public enum HelpLinks {
    public static let guide = URL(string: "https://osmates.com/docs") ?? URL(filePath: "/")
    // Help > Report a Problem…: the guide's page, which says where to report today, so a new place needs no app change
    // (ADR-0216).
    public static let reportProblem = URL(string: "https://osmates.com/docs/report-a-problem") ?? URL(filePath: "/")
    // The newest release, or the newest beta while there is none (ADR-0230 point 13).
    public static let download = URL(string: "https://osmates.com/download") ?? URL(filePath: "/")
    // The guide's page on connecting agents, which the welcome's agents page offers when it finds none.
    public static let agents = URL(string: "https://osmates.com/docs/agents") ?? URL(filePath: "/")
    public static let whyOSMates = URL(string: "https://osmates.com/docs/why-osmates") ?? URL(filePath: "/")
    // Discussions has this one category (ADR-0229 point 7).
    public static let questions =
        URL(string: "https://github.com/osmates/osmates/discussions/categories/q-a") ?? URL(filePath: "/")
}
