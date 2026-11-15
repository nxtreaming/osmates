import OSMatesDomain

// How this Mac's GPU aligns the rows of a linear texture in each format of a Windows guest's surfaces, which osmatesd
// reads at its start and each engine asks again before it starts a renderer (ADR-0193).
public protocol LinearTextureSupport: Sendable {
    var alignments: [LinearTextureAlignment] { get }
}
