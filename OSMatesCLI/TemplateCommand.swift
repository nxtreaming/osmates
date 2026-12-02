import ArgumentParser
import Foundation
import OSMatesClients
import OSMatesDomain
import OSMatesMCP
import OSMatesPlatform

// A shut-down machine becomes a template that `vm clone` makes machines from (ADR-0161).
struct TemplateCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "template",
        abstract: "Make a shut-down machine a template that new machines are cloned from, list templates, turn one "
            + "back into a machine, and push and pull templates through OCI registries.",
        discussion: """
            A template never starts or changes, so every machine made from it starts from the same disk. \
            `osmates vm clone <template> <name>` makes one: an APFS clone that takes seconds and no space until it \
            writes, and a machine like any other, whose writes never reach the template. It takes the template's \
            settings, and --snapshot starts it from one of the template's snapshots.
            """,
        subcommands: [Make.self, List.self, Remove.self, Push.self, Pull.self, Repositories.self]
    )

    struct Make: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Make a shut-down machine a template.",
            discussion: """
                From then on it doesn't start, and its settings and disk don't change: `vm start`, `vm set` (with \
                --disk too), `vm egress`, `vm disc`, `vm resize`, `snapshot create`, `snapshot revert` and \
                `vm compact` are refused. It can be cloned, exported and deleted, and its snapshots listed, \
                renamed and deleted. Deleting it leaves the machines made from it as they are: each keeps its own \
                disk. A running, suspended or temporary machine, and one a program owns, is refused. It no longer \
                starts at login. Making a template of a template changes nothing. Making a template needs OSMates \
                Pro.
                """)

        @Argument(help: "The machine's name or identifier.")
        var machine: String

        @OptionGroup var output: OutputOptions<MachineDetails>

        func run() async throws {
            let template = try await makeService().makeTemplate(of: machine)
            if output.json {
                try output.printJSON(template)
                return
            }
            print(
                "\(template.name) is a template. Make a machine from it with "
                    + "`osmates vm clone \(template.name) <name>`.")
        }
    }

    struct List: AsyncParsableCommand, JSONCommand {
        static let alternativeFlag: String? = "remote"

        static let configuration = CommandConfiguration(
            abstract: "List the templates, each with the machines made from it, or your organization's images.",
            discussion: """
                A machine made before the template last changed, as when it was turned back into a machine, run and \
                made a template again, is listed apart: its disk is of the template as it was then. --remote lists \
                the images in your organization's repositories instead, or in yours when it names none: each tag \
                with its digest, who published it and, when your organization names signing keys, whether its \
                signature holds. The login is Docker's, as for `template pull`. Listing them needs OSMates Team.
                """)

        @Flag(help: "List the images in your organization's repositories.")
        var remote = false

        @OptionGroup var output: JSONOutput<[TemplateMachine], OrganizationImageListing>

        func run() async throws {
            if remote {
                try await listRemote()
                return
            }
            let templates = try await makeService().library().templates
            if output.json {
                try output.printJSON(templates)
                return
            }
            for template in templates {
                print(VirtualMachineToolbox.describe(template, cloneWith: "`osmates vm clone`"))
            }
        }

        private func listRemote() async throws {
            let service = makeService()
            let list = try await service.imageRepositories()
            let logins = await DockerCredentials().credentials(forRepositories: list.repositories)
            let listing = try await service.organizationImages(credentials: logins.credentials)
            if output.json {
                try output.printJSON(alternative: listing)
                return
            }
            for line in logins.problems + TemplateText.lines(listing) {
                print(line)
            }
        }
    }

    // The repositories `template list --remote` and the creator read (ADR-0197).
    struct Repositories: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show or set the repositories your team's images come from.",
            discussion: """
                With repositories, they replace yours; with --clear, yours are removed; with neither, the command \
                shows them. Give each as registry/repository, without a tag. When your organization names its \
                repositories, they are shown and yours can't be set. Setting them needs OSMates Team.
                """)

        @Argument(help: "Each repository, as ghcr.io/acme/base.")
        var repositories: [String] = []

        @Flag(help: "Remove your repositories.")
        var clear = false

        @OptionGroup var output: OutputOptions<ImageRepositoryList>

        func validate() throws {
            guard !(clear && !repositories.isEmpty) else { throw ValidationError("Give repositories or --clear.") }
            for repository in repositories {
                if case .failure(let error) = ImageRepository.parse(repository) {
                    throw ValidationError(error.description)
                }
            }
        }

        func run() async throws {
            let service = makeService()
            let list: ImageRepositoryList
            if clear || !repositories.isEmpty {
                list = try await service.setImageRepositories(
                    repositories.compactMap { try? ImageRepository.parse($0).get() })
            } else {
                list = try await service.imageRepositories()
            }
            if output.json {
                try output.printJSON(list)
                return
            }
            for line in TemplateText.lines(list) {
                print(line)
            }
        }
    }

    struct Remove: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Turn a template back into a machine that starts and changes.",
            discussion: """
                The machines made from it keep their disks: once it runs, its writes are its own, as theirs are. \
                Make it a template again to give new machines what it has then; `template list` tells the machines \
                made before apart.
                """)

        @Argument(help: "The template's name or identifier.")
        var template: String

        @OptionGroup var output: OutputOptions<MachineDetails>

        func run() async throws {
            let machine = try await makeService().removeTemplate(of: template)
            if output.json {
                try output.printJSON(machine)
                return
            }
            print("\(machine.name) is a machine again. Start it with `osmates vm start \(machine.name)`.")
        }
    }

    // Templates through OCI registries (ADR-0186).
    struct Push: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Push a template to an OCI registry.",
            discussion: """
                The template goes as an OCI artifact: its settings, then its disks and firmware files in chunks of \
                32 MiB, each named by its SHA-256. Chunks of zeros stay behind, and chunks the registry has are not \
                sent again, so a push that stopped goes on when run again. The guest's accounts, keys and files go \
                with it; its password, shares, credentials, forwarded ports and snapshots don't. The login is \
                Docker's: run `docker login <registry>` first, or give --username and the password or token on \
                standard input. A registry on this Mac can answer plain HTTP; every other one needs HTTPS. Pushing \
                a template needs OSMates Pro.
                """)

        @Argument(help: "The template's name or identifier.")
        var template: String

        @Argument(help: "Where it goes: registry/repository:tag, as ghcr.io/acme/base:1.0; latest without a tag.")
        var reference: String

        @Option(help: "The registry's user name; the password or token comes from standard input.")
        var username: String?

        @Option(help: "Who the image says published it, as `template list --remote` shows. Default: none.")
        var publisher: String?

        @OptionGroup var output: OutputOptions<ImagePushResult>

        func validate() throws {
            let parsed = try RegistryLogin.reference(reference)
            guard parsed.digest == nil else { throw ValidationError("A push gives a tag, not a digest.") }
            if let publisher, ImagePushRequest.checkedPublisher(publisher) == nil {
                throw ValidationError("A publisher is one line of at most 256 characters.")
            }
        }

        func run() async throws {
            let reference = try RegistryLogin.reference(reference)
            let credential = try await RegistryLogin.credential(for: reference, username: username)
            let service = makeService()
            let interrupt = JobInterrupt(service)
            defer { interrupt.end() }
            let request = ImagePushRequest(
                template: template, reference: reference, credential: credential, publisher: publisher)
            let job = try await service.startJob(.pushTemplate(request))
            let status = try await follow(job, in: service, quiet: output.json, interrupt: interrupt)
            guard case .pushed(let result) = try result(of: status) else { return }
            if output.json {
                try output.printJSON(result)
                return
            }
            print(result.line)
        }
    }

    struct Pull: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Pull a template from an OCI registry into the library.",
            discussion: """
                The image's manifest and settings are checked before anything is written, and each chunk against its \
                SHA-256 as it comes. The template appears in the library once every chunk is in. A pull that stopped \
                keeps what it received, and the next pull of the same image goes on from there. The new template has \
                its own identity and MAC address, and no password: set one with `osmates vm password` if you use \
                `vm sign-in`. Name the image by tag, or by digest to get exactly one push. The login is Docker's, \
                as for `template push`; a public image needs none. When your organization names signing keys, the \
                image's cosign signature is checked before anything is written, and an image without one is \
                refused. Pulling works in every edition.
                """)

        @Argument(help: "The image: registry/repository:tag or registry/repository@sha256:<digest>.")
        var reference: String

        @Argument(help: "The template's name. Default: the last part of the repository.")
        var name: String?

        @Option(help: "The registry's user name; the password or token comes from standard input.")
        var username: String?

        @OptionGroup var output: OutputOptions<ImagePullResult>

        func validate() throws {
            let parsed = try RegistryLogin.reference(reference)
            if let name {
                do {
                    try MachineName.validate(name)
                } catch {
                    throw ValidationError("\(name) is not a machine name: \(error).")
                }
            } else if parsed.suggestedName == nil {
                throw ValidationError("\(parsed.repository) gives no machine name: name the template.")
            }
        }

        func run() async throws {
            let reference = try RegistryLogin.reference(reference)
            let credential = try await RegistryLogin.credential(for: reference, username: username)
            let service = makeService()
            let interrupt = JobInterrupt(service)
            defer { interrupt.end() }
            let request = ImagePullRequest(reference: reference, name: name, credential: credential)
            let job = try await service.startJob(.pullTemplate(request))
            let status = try await follow(job, in: service, quiet: output.json, interrupt: interrupt)
            guard case .pulled(let result) = try result(of: status) else { return }
            if output.json {
                try output.printJSON(result)
                return
            }
            print(result.line)
            print("Make a machine from it with `osmates vm clone \(result.template.name) <name>`.")
        }
    }
}

// The registry login a push or a pull sends: the one given, or Docker's for the registry (ADR-0186).
enum RegistryLogin {
    static func reference(_ text: String) throws -> RegistryReference {
        do {
            return try RegistryReference(parsing: text)
        } catch {
            throw ValidationError(error.description)
        }
    }

    static func credential(for reference: RegistryReference, username: String?) async throws -> RegistryCredential? {
        if let username {
            let secret = try SecretInput.read(prompt: "Password or token of \(username) for \(reference.registry): ")
            return RegistryCredential(username: username, secret: String(decoding: secret, as: UTF8.self))
        }
        do {
            return try await DockerCredentials().credential(for: reference)
        } catch let error as DockerCredentialError {
            throw CommandLineFailure.explained(Explanation(problem: error.description, kind: .wrongInput))
        }
    }
}
